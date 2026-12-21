-- Module: modules/plugin_scanner.lua
-- Live plugin catalog for REAPER (VST2, VST3, AU, CLAP).
--
-- The authoritative source of what is installed is REAPER itself
-- (EnumInstalledFX). Legacy cache files (reaper-vstplugins*.ini,
-- reaper-auplugins*.ini, reaper-clap*.ini) are only used to enrich entries with
-- file paths, GUIDs and REAPER's own category tags. Cache files belonging to a
-- different OS/architecture are ignored, so a Mac cache copied next to a
-- Windows install (or vice versa) can no longer pollute the browser.

local PluginScanner = {}

local os_name = reaper.GetOS() or ""
local is_windows = os_name:sub(1, 3) == "Win"
local is_mac = os_name:find("OSX") ~= nil or os_name:lower():find("mac") ~= nil
local is_linux = os_name:lower():find("linux") ~= nil

local function file_exists(path)
  if not path or path == "" then return false end
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function trim(str)
  if not str then return "" end
  return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Normalization helpers used to match REAPER's installed FX names to cache rows
local function norm_full(str)
  if not str or str == "" then return "" end
  local s = str:lower():gsub("%s*!%s*!%s*!.*$", "")
  return (s:gsub("[%s%p%_]", ""))
end

local function norm_short(str)
  if not str or str == "" then return "" end
  local s = str:lower():gsub("%s*!%s*!%s*!.*$", ""):gsub("%s*%b()", "")
  return (s:gsub("[%s%p%_]", ""))
end

-- Clean string for fuzzy matching
local function clean_name(str)
  if not str then return "" end
  return str:lower():gsub("[%s%p%_]", "")
end

local function display_name_from(full_name)
  if not full_name or full_name == "" then return "" end
  local disp = full_name:gsub("%s+[Mm]ono%s*$", "")
                     :gsub("%s+[Ss]tereo%s*$", "")
                     :gsub("%s*%b()", "")
  disp = trim(disp)
  if disp == "" then disp = trim(full_name) end
  return disp
end

local function is_channel_tag(tag)
  local t = trim(tag):lower():gsub("%s+", "")
  if t == "" then return false end
  return t == "mono" or t == "stereo" or t == "m/s" or t == "m->s" or t == "s->s"
    or t == "m" or t == "s"
    or t == "x64" or t == "x86" or t == "64bit" or t == "32bit"
    or t:match("^%d+out$") ~= nil
    or t:match("^%d+in$") ~= nil
    or t:match("^%d+ch$") ~= nil
    or t:match("^%d+%.%d$") ~= nil
end

-- Last parenthetical group that is a vendor, not "(32 out)" / "(Stereo)" etc.
local function extract_vendor(name)
  if not name then return nil end
  local vendor = nil
  for group in name:gmatch("%(([^()]*)%)") do
    if not is_channel_tag(group) then
      vendor = trim(group)
    end
  end
  if vendor == "" then vendor = nil end
  return vendor
end

-- Load REAPER's official category & developer tags from reaper-fxtags.ini
local function load_reaper_fx_tags(res_path)
  local tag_file = res_path .. "/reaper-fxtags.ini"
  local f = io.open(tag_file, "r")
  if not f then return {}, {} end

  local cat_map = {}
  local vendor_map = {}

  local current_section = ""
  for line in f:lines() do
    local l = trim(line)
    if l:sub(1, 1) == "[" and l:sub(-1) == "]" then
      current_section = l:sub(2, -2):lower()
    elseif l:find("=") then
      local key, tag = l:match("^([^=]+)=(.*)$")
      if key and tag then
        key = trim(key)
        tag = trim(tag)
        local k_low = key:lower()

        if current_section == "category" or current_section == "tag" or current_section == "user" then
          cat_map[k_low] = tag
          cat_map[clean_name(key)] = tag
        elseif current_section == "developer" or current_section == "vendor" then
          vendor_map[k_low] = tag
          vendor_map[clean_name(key)] = tag
        end
      end
    end
  end
  f:close()

  return cat_map, vendor_map
end

-- Auto-classify plugin category based on REAPER fxtags + keywords/flags
local function detect_category(name, val, raw_line, fxtag, is_instrument)
  if is_instrument then return "Instruments" end

  local tag = fxtag or ""
  local t_low = tag:lower()
  local s = (name .. " " .. (val or "") .. " " .. (raw_line or "")):lower()

  -- 1. Instruments
  if s:find("!!!vsti") or t_low:find("synth") or t_low:find("instrument") or t_low:find("sampler") or
     s:find("synth") or s:find("sampler") or s:find("piano") or s:find("organ") or s:find("drum") or s:find("keyboard") or
     s:find("instrument") or s:find("clavinet") or s:find("farfisa") or s:find("mellotron") or s:find("bass") or s:find("strings") or s:find("brass") then
    return "Instruments"
  end

  -- 2. Compressors
  if t_low:find("dynamic") or t_low:find("compressor") or t_low:find("limiter") or t_low:find("gate") or
     s:find("comp") or s:find("limiter") or s:find("gate") or s:find("deess") or
     s:find("clipper") or s:find("dynamic") or s:find("stress") or s:find("transient") or s:find("maximizer") then
    return "Compressors"
  end

  -- 3. EQ & Filters
  if t_low:find("eq") or t_low:find("filter") or t_low:find("equaliz") or
     s:find("eq") or s:find("filter") or s:find("equaliz") or s:find("spectrogram") or s:find("analyzer") or s:find("curve") then
    return "EQ & Filters"
  end

  -- 4. Reverbs
  if t_low:find("reverb") or t_low:find("room") or t_low:find("space") or
     s:find("reverb") or s:find("room") or s:find("space") or s:find("chamber") or s:find("ambience") or s:find("plate") or s:find("hall") or s:find("verb") then
    return "Reverbs"
  end

  -- 5. Delays
  if t_low:find("delay") or t_low:find("echo") or
     s:find("delay") or s:find("echo") or s:find("tape stop") or s:find("repeat") or s:find("dub") then
    return "Delays"
  end

  -- 6. Modulation
  if t_low:find("modulation") or
     s:find("chorus") or s:find("flanger") or s:find("phaser") or s:find("modulat") or
     s:find("dimension") or s:find("tremolo") or s:find("vibrato") or s:find("rotary") or s:find("ensemble") then
    return "Modulation"
  end

  -- 7. Distortion
  if t_low:find("distortion") or t_low:find("saturation") or t_low:find("amp") or
     s:find("distort") or s:find("saturat") or s:find("overdrive") or s:find("drive") or
     s:find("fuzz") or s:find("bitcrush") or s:find("tape") or s:find("tube") or s:find("amp") or s:find("preamp") then
    return "Distortion"
  end

  -- 8. Pitch & Vocal
  if t_low:find("pitch") or t_low:find("vocal") or t_low:find("voice") or
     s:find("pitch") or s:find("vocoder") or s:find("voice") or s:find("vocal") or s:find("harmoniz") or s:find("tune") or s:find("autotune") or s:find("restoration") then
    return "Pitch & Vocal"
  end

  return "Utilities"
end

-- Strip common suffixes (Mono, Stereo, _v4, etc.) for snapshot matching
local function strip_suffixes(str)
  if not str then return "" end
  local s = str:gsub("%s+[Mm]ono%s*$", "")
               :gsub("%s+[Ss]tereo%s*$", "")
               :gsub("%s+5%.1%s*$", "")
               :gsub("%s+5%.0%s*$", "")
               :gsub("%s*%(m%)%s*$", "")
               :gsub("%s*%(s%)%s*$", "")
               :gsub("%_v%d+%s*$", "")
               :gsub("%s+v%d+%s*$", "")
  return s
end

-- Get potential Cubase & REAPER Snapshot directory paths (only ones that exist)
function PluginScanner.get_cubase_snapshot_paths(custom_path)
  local paths = {}
  local seen = {}

  local function add(path)
    if not path or path == "" then return end
    local normalized = path:gsub("\\", "/")
    if not seen[normalized] then
      seen[normalized] = true
      table.insert(paths, path)
    end
  end

  if custom_path and custom_path ~= "" then
    add(custom_path)
  end

  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
  local res_path = reaper.GetResourcePath()

  if is_windows then
    local appdata = os.getenv("APPDATA") or (home .. "/AppData/Roaming")
    local docs = home .. "/Documents"
    add(docs .. "/Reaper/Thumbnails")
    add(home .. "/Yandex.Disk.localized/StudioPro/Snapshots")
    add(docs .. "/Steinberg/VST Thumbnails")
    add(appdata .. "/Steinberg/VST Audio Plugins Snapshots")
    add(appdata .. "/Steinberg/VST Thumbnails")
    add(res_path .. "/snapshots")
  else
    add(home .. "/Documents/Reaper/Thumbnails")
    add(home .. "/Yandex.Disk.localized/StudioPro/Snapshots")
    add(home .. "/Documents/Steinberg/VST Thumbnails")
    add(home .. "/Library/Application Support/Steinberg/VST Audio Plugins Snapshots")
    add(home .. "/Library/Preferences/Cubase 13/VST Audio Plugins Snapshots")
    add(home .. "/Library/Preferences/Cubase 12/VST Audio Plugins Snapshots")
    add(home .. "/Library/Preferences/Cubase 11/VST Audio Plugins Snapshots")
    add(res_path .. "/snapshots")
  end

  return paths
end

-- Scan directory recursively for snapshot image files (.png, .jpg)
local function scan_dir_recursive(dir, map)
  if not dir or dir == "" then return end

  local idx = 0
  repeat
    local file = reaper.EnumerateFiles(dir, idx)
    if file then
      local ext = file:match("^.+(%..+)$")
      if ext then
        ext = ext:lower()
        if file:sub(1, 1) ~= "." and (ext == ".png" or ext == ".jpg" or ext == ".jpeg") then
          local full_path = dir .. "/" .. file
          local name_without_ext = file:match("^(.+)%..+$") or file

          map[name_without_ext:upper()] = full_path
          map[name_without_ext:lower()] = full_path

          local cleaned = clean_name(name_without_ext)
          if not map[cleaned] then
            map[cleaned] = full_path
          end
        end
      end
      idx = idx + 1
    end
  until not file

  idx = 0
  repeat
    local subdir = reaper.EnumerateSubdirectories(dir, idx)
    if subdir and subdir ~= "Candidates" and subdir ~= ".ReaPrettyBrowser" then
      scan_dir_recursive(dir .. "/" .. subdir, map)
    end
    idx = idx + 1
  until not subdir
end

function PluginScanner.scan_snapshots(snapshot_dirs)
  local map = {}
  for _, dir in ipairs(snapshot_dirs) do
    scan_dir_recursive(dir, map)
  end
  return map
end

-- Snapshot matching algorithm
local function find_snapshot(snapshot_map, name, clean_display, vendor, guid)
  if not snapshot_map then return nil end

  if guid and guid ~= "" then
    local g_up = guid:upper()
    if snapshot_map[g_up] then return snapshot_map[g_up] end
    local g_low = guid:lower()
    if snapshot_map[g_low] then return snapshot_map[g_low] end
    local c_guid = clean_name(guid)
    if snapshot_map[c_guid] then return snapshot_map[c_guid] end
  end

  local c_name = clean_name(name)
  if c_name ~= "" and snapshot_map[c_name] then return snapshot_map[c_name] end

  local c_disp = clean_name(clean_display)
  if c_disp ~= "" and snapshot_map[c_disp] then return snapshot_map[c_disp] end

  local stripped = strip_suffixes(clean_display)
  local c_strip = clean_name(stripped)
  if c_strip ~= "" and snapshot_map[c_strip] then return snapshot_map[c_strip] end

  for map_key, img_path in pairs(snapshot_map) do
    if #map_key >= 3 then
      if (c_disp ~= "" and (c_disp:find(map_key, 1, true) or map_key:find(c_disp, 1, true))) or
         (c_strip ~= "" and (c_strip:find(map_key, 1, true) or map_key:find(c_strip, 1, true))) then
        return img_path
      end
    end
  end

  return nil
end

-- Enumerate INI cache files that belong to the current OS/architecture only.
local function get_cache_files(res_path, prefix, exclude_ext)
  local files = {}
  local idx = 0
  repeat
    local fn = reaper.EnumerateFiles(res_path, idx)
    if fn then
      local low = fn:lower()
      local matches_prefix = low:sub(1, #prefix) == prefix
      local matches_ext = (not exclude_ext) or low:sub(-#exclude_ext) ~= exclude_ext
      if matches_prefix and matches_ext and low:sub(-4) == ".ini" then
        local keep = true
        if low:find("%-bc%.ini$") then
          keep = false
        elseif is_windows and (low:find("arm64") or low:find("macos") or low:find("linux")) then
          keep = false
        elseif is_mac and (low:find("win") or low:find("linux")) then
          keep = false
        elseif is_linux and (low:find("win") or low:find("macos") or low:find("osx")) then
          keep = false
        end
        if keep then
          table.insert(files, res_path .. "/" .. fn)
        end
      end
      idx = idx + 1
    end
  until not fn
  table.sort(files)
  return files
end

-- Cache records are {type, full_name, display, vendor, guid, raw_key, file_name, is_inst}
local function add_cache_record(records, rec)
  if rec and rec.full_name and rec.full_name ~= "" then
    table.insert(records, rec)
  end
end

local function parse_vst_cache(res_path, records, fxtag_vendors)
  for _, ini_path in ipairs(get_cache_files(res_path, "reaper-vstplugins", nil)) do
    local f = io.open(ini_path, "r")
    if f then
      for line in f:lines() do
        local key, val = line:match("^([^=]+)=(.*)$")
        if key and val then
          key = trim(key)
          local file_key = key:gsub("<%d+$", "")
          local is_vst3 = file_key:lower():match("%.vst3$") ~= nil
          local name_part = val:match("([^,]+)$")
          if name_part then
            local is_inst = name_part:find("!!!VSTi", 1, true) ~= nil
            name_part = name_part:gsub("%s*!%s*!%s*!.*$", "")
            name_part = trim(name_part)
            if name_part ~= "" and name_part ~= "<SHELL>" and not name_part:match("^%x+$") then
              local guid = val:match("%{([%x]+),")
              local display = display_name_from(name_part)
              local vendor = fxtag_vendors[name_part:lower()]
                or fxtag_vendors[display:lower()]
                or extract_vendor(name_part)
                or "Unknown Vendor"

              add_cache_record(records, {
                type = is_vst3 and "VST3" or "VST",
                full_name = name_part,
                display = display,
                vendor = vendor,
                guid = guid,
                raw_key = file_key,
                file_name = file_key:match("([^/\\]+)$") or file_key,
                is_inst = is_inst,
              })
            end
          end
        end
      end
      f:close()
    end
  end
end

local function parse_au_cache(res_path, records, fxtag_vendors)
  if not is_mac then return end
  for _, ini_path in ipairs(get_cache_files(res_path, "reaper-auplugins", nil)) do
    local f = io.open(ini_path, "r")
    if f then
      for line in f:lines() do
        local key, val = line:match("^([^=]+)=(.*)$")
        if key then
          key = trim(key)
          if key ~= "" and key:lower() ~= "auplugins" then
            local vendor, name_part = key:match("^([^:]+):%s*(.+)$")
            if not name_part then
              name_part = key
              vendor = "AudioUnit"
            end
            name_part = trim(name_part)
            local is_inst = (val or ""):find("<inst>", 1, true) ~= nil
            local display = name_part:gsub("%s*%b()", "")
            if display == "" then display = name_part end

            add_cache_record(records, {
              type = "AU",
              full_name = key,
              display = display,
              vendor = fxtag_vendors[name_part:lower()] or vendor or "AudioUnit",
              guid = nil,
              raw_key = key,
              file_name = name_part,
              is_inst = is_inst,
            })
          end
        end
      end
      f:close()
    end
  end
end

local function parse_clap_cache(res_path, records, fxtag_vendors)
  for _, ini_path in ipairs(get_cache_files(res_path, "reaper-clap", nil)) do
    local f = io.open(ini_path, "r")
    if f then
      local section = nil
      for line in f:lines() do
        local sec = line:match("^%[([^%]]+)%]%s*$")
        if sec then
          section = trim(sec)
        elseif section and line:find("|", 1, true) then
          local val = line:match("^[^=]+=(.*)$")
          local flags, name_part = (val or ""):match("^([^|]*)|(.*)$")
          name_part = trim(name_part or "")
          if name_part ~= "" and name_part ~= "<SHELL>" then
            local display = display_name_from(name_part)
            add_cache_record(records, {
              type = "CLAP",
              full_name = name_part,
              display = display,
              vendor = fxtag_vendors[name_part:lower()]
                or extract_vendor(name_part)
                or "Unknown Vendor",
              guid = nil,
              raw_key = section,
              file_name = section:match("([^/\\]+)$") or section,
              is_inst = (flags or ""):match("(%d)%s*$") == "1",
            })
          end
        end
      end
      f:close()
    end
  end
end

local function build_record_index(records)
  local index = {}

  local function add_key(rec, variant)
    if not variant or variant == "" then return end
    for _, normalizer in ipairs({ norm_full, norm_short }) do
      local n = normalizer(variant)
      if n ~= "" then
        local key = rec.type .. "|" .. n
        if not index[key] then index[key] = {} end
        table.insert(index[key], rec)
      end
    end
  end

  for _, rec in ipairs(records) do
    add_key(rec, rec.full_name)
    add_key(rec, rec.display)
    if rec.type == "AU" then
      add_key(rec, rec.vendor .. " " .. rec.display)
    end
  end

  return index
end

local function pick_record(list)
  if not list or #list == 0 then return nil end
  if #list == 1 then return list[1] end

  -- Prefer an entry whose file can be verified on disk. This is a cheap check;
  -- the full plugin-folder index is only built when a path is actually needed.
  for _, rec in ipairs(list) do
    if rec.raw_key and file_exists(rec.raw_key) then return rec end
  end

  return list[1]
end

local function find_record(index, fx_type, name_variants)
  for _, variant in ipairs(name_variants) do
    for _, normalizer in ipairs({ norm_full, norm_short }) do
      local n = normalizer(variant)
      if n ~= "" then
        local rec = pick_record(index[fx_type .. "|" .. n])
        if rec then return rec end
      end
    end
  end
  return nil
end

local FX_PREFIXES = {
  vst3i = { type = "VST3", inst = true },
  vst3 = { type = "VST3" },
  vsti = { type = "VST", inst = true },
  vst = { type = "VST" },
  aui = { type = "AU", inst = true },
  au = { type = "AU" },
  clapi = { type = "CLAP", inst = true },
  clap = { type = "CLAP" },
}

local function parse_fx_name(name)
  if not name then return nil end
  local prefix, rest = name:match("^([%a]+%d*[iI]?):%s*(.+)$")
  if not prefix then return nil end
  local spec = FX_PREFIXES[prefix:lower()]
  if not spec then return nil end
  rest = trim(rest)
  if rest == "" then return nil end
  return spec.type, rest, spec.inst == true
end

local function build_plugins_from_installed(records, index, fxtag_cats, fxtag_vendors)
  local plugins = {}
  local seen = {}
  local total = 0
  local info = { source = "installed", installed = 0, cache_matched = 0, cache_records = #records }

  if not reaper.APIExists("EnumInstalledFX") then
    info.source = "cache"
    return nil, info
  end

  local i = 0
  while true do
    local retval, name, fx_ident = reaper.EnumInstalledFX(i)
    if not retval or not name or name == "" then break end

    local fx_type, rest, prefix_inst = parse_fx_name(name)
    if fx_type then
      total = total + 1

      local display_inst = display_name_from(rest)
      local rec = find_record(index, fx_type, { rest, display_inst })

      local full_name = rec and rec.full_name or rest
      local display = rec and rec.display or display_inst
      local vendor = rec and rec.vendor or fxtag_vendors[rest:lower()] or extract_vendor(rest) or "Unknown Vendor"
      local is_inst = prefix_inst or (rec and rec.is_inst) or false

      local ident = fx_type .. ": " .. full_name
      local uid = ident
      local dedupe_key = fx_type .. "::" .. norm_full(full_name)

      if not seen[dedupe_key] then
        local fxtag = fxtag_cats[rest:lower()]
          or fxtag_cats[display:lower()]
          or (rec and (fxtag_cats[rec.full_name:lower()] or fxtag_cats[rec.display:lower()]))

        -- Only keep a full path here when it is a real path; bare cache keys
        -- (e.g. "Pro-Q 3.vst3") are resolved lazily by resolve_plugin_path.
        local file_path = nil
        if rec and rec.raw_key and rec.raw_key:find("[/\\]") then
          file_path = rec.raw_key
        end

        seen[dedupe_key] = true
        table.insert(plugins, {
          name = display,
          full_name = full_name,
          raw_key = rec and rec.raw_key or nil,
          file_path = file_path,
          file_name = rec and rec.file_name or nil,
          guid = rec and rec.guid or nil,
          vendor = vendor,
          type = fx_type,
          is_instrument = is_inst,
          category = detect_category(full_name, name, rec and rec.raw_key or "", fxtag, is_inst),
          ident = ident,
          uid = uid,
          reaper_ident = fx_ident,
          reaper_name = name,
        })
      end

      if rec then info.cache_matched = info.cache_matched + 1 end
    end

    i = i + 1
  end

  info.installed = total
  return plugins, info
end

local function build_plugins_from_cache(records, fxtag_cats, fxtag_vendors)
  local plugins = {}
  local seen = {}
  local info = { source = "cache", installed = 0, cache_matched = #records, cache_records = #records }

  for _, rec in ipairs(records) do
    local dedupe_key = rec.type .. "::" .. norm_full(rec.full_name)
    if not seen[dedupe_key] then
      seen[dedupe_key] = true
      local fxtag = fxtag_cats[rec.full_name:lower()] or fxtag_cats[rec.display:lower()]
      table.insert(plugins, {
        name = rec.display,
        full_name = rec.full_name,
        raw_key = rec.raw_key,
        file_path = rec.raw_key,
        file_name = rec.file_name,
        guid = rec.guid,
        vendor = rec.vendor,
        type = rec.type,
        is_instrument = rec.is_inst,
        category = detect_category(rec.full_name, rec.raw_key or "", rec.raw_key or "", fxtag, rec.is_inst),
        ident = rec.type .. ": " .. rec.full_name,
        uid = rec.type .. ": " .. rec.full_name,
      })
    end
  end

  info.installed = #plugins
  return plugins, info
end

-- Resolve a plugin file for "Reveal in Explorer/Finder".
-- Cache keys are often just file names (e.g. Pro-Q 3.vst3), so the plugin
-- folders are indexed lazily once per session.
local path_index = nil
local path_index_norm = nil
local path_index_dirs = nil

local function expand_env(path)
  return (path:gsub("%%([%w_]+)%%", function(name)
    return os.getenv(name) or ""
  end))
end

local function add_search_dir(dirs, seen, path)
  if not path or path == "" then return end
  path = expand_env(path)
  path = path:gsub("\\", "/"):gsub("/+$", "")
  if path == "" or seen[path:lower()] then return end
  seen[path:lower()] = true
  table.insert(dirs, path)
end

local function get_search_dirs()
  local dirs = {}
  local seen = {}

  -- VST/CLAP search paths stored by REAPER
  local ini_path = reaper.GetResourcePath() .. "/reaper.ini"
  local f = io.open(ini_path, "r")
  if f then
    for line in f:lines() do
      local key, val = line:match("^([%w_]+)=(.*)$")
      if key then
        local k = key:lower()
        if k == "vstpath64" or k == "vstpath" or k == "clappath64" or k == "clappath" or k == "vst3path" then
          for entry in val:gmatch("[^;]+") do
            add_search_dir(dirs, seen, trim(entry))
          end
        elseif k == "lastcwd" then
          add_search_dir(dirs, seen, trim(val))
        end
      end
    end
    f:close()
  end

  if is_windows then
    add_search_dir(dirs, seen, (os.getenv("ProgramFiles") or "C:/Program Files") .. "/Common Files/VST3")
    add_search_dir(dirs, seen, (os.getenv("ProgramFiles") or "C:/Program Files") .. "/Common Files/CLAP")
    add_search_dir(dirs, seen, (os.getenv("ProgramFiles") or "C:/Program Files") .. "/Common Files/VST2")
    add_search_dir(dirs, seen, (os.getenv("ProgramFiles") or "C:/Program Files") .. "/VstPlugins")
    add_search_dir(dirs, seen, (os.getenv("ProgramFiles(x86)") or "C:/Program Files (x86)") .. "/VstPlugins")
    add_search_dir(dirs, seen, (os.getenv("LOCALAPPDATA") or "") .. "/Programs/Common/VST3")
    add_search_dir(dirs, seen, (os.getenv("LOCALAPPDATA") or "") .. "/Programs/Common/CLAP")
  elseif is_mac then
    add_search_dir(dirs, seen, "/Library/Audio/Plug-Ins/VST3")
    add_search_dir(dirs, seen, "/Library/Audio/Plug-Ins/VST")
    add_search_dir(dirs, seen, "/Library/Audio/Plug-Ins/CLAP")
    add_search_dir(dirs, seen, "/Library/Audio/Plug-Ins/Components")
    local home = os.getenv("HOME") or ""
    add_search_dir(dirs, seen, home .. "/Library/Audio/Plug-Ins/VST3")
    add_search_dir(dirs, seen, home .. "/Library/Audio/Plug-Ins/VST")
    add_search_dir(dirs, seen, home .. "/Library/Audio/Plug-Ins/CLAP")
    add_search_dir(dirs, seen, home .. "/Library/Audio/Plug-Ins/Components")
  elseif is_linux then
    add_search_dir(dirs, seen, "/usr/lib/vst3")
    add_search_dir(dirs, seen, "/usr/local/lib/vst3")
    add_search_dir(dirs, seen, "/usr/lib/vst")
    add_search_dir(dirs, seen, "/usr/local/lib/vst")
    add_search_dir(dirs, seen, "/usr/lib/clap")
    add_search_dir(dirs, seen, "/usr/local/lib/clap")
  end

  if reaper.APIExists("GetExePath") then
    local exe = reaper.GetExePath()
    if exe and exe ~= "" then
      add_search_dir(dirs, seen, exe:match("^(.*)[/\\]") or exe)
    end
  end
  add_search_dir(dirs, seen, reaper.GetResourcePath())

  return dirs
end

local PLUGIN_EXTENSIONS = { dll = true, vst3 = true, clap = true, component = true, vst = true }

local function index_plugin_dir(dir, depth, max_depth)
  if depth > max_depth then return end

  local function remember(name, full)
    local low = name:lower()
    path_index[low] = path_index[low] or full
    local norm = clean_name(name)
    if norm ~= "" then
      path_index_norm[norm] = path_index_norm[norm] or full
    end
  end

  local idx = 0
  repeat
    local file = reaper.EnumerateFiles(dir, idx)
    if file then
      local low = file:lower()
      local ext = low:match("%.([%w]+)$")
      if ext and PLUGIN_EXTENSIONS[ext] then
        remember(file, dir .. "/" .. file)
      end
      idx = idx + 1
    end
  until not file

  idx = 0
  repeat
    local subdir = reaper.EnumerateSubdirectories(dir, idx)
    if subdir then
      local low = subdir:lower()
      local ext = low:match("%.([%w]+)$")
      if ext and (ext == "vst3" or ext == "component") then
        remember(subdir, dir .. "/" .. subdir)
      elseif not low:match("^%.") then
        index_plugin_dir(dir .. "/" .. subdir, depth + 1, max_depth)
      end
      idx = idx + 1
    end
  until not subdir
end

local function ensure_path_index()
  if path_index then return end
  path_index = {}
  path_index_norm = {}
  path_index_dirs = get_search_dirs()
  for _, dir in ipairs(path_index_dirs) do
    index_plugin_dir(dir, 0, 6)
  end
end

--- Return an existing plugin file for a catalog entry, or nil.
function PluginScanner.resolve_plugin_path(plugin)
  if not plugin then return nil end

  local candidates = { plugin.file_path or "", plugin.raw_key or "" }
  for _, path in ipairs(candidates) do
    if path and path ~= "" and file_exists(path) then
      return path
    end
  end

  ensure_path_index()

  local bases = { plugin.file_name or "", plugin.name or "", plugin.full_name or "" }
  for _, base in ipairs(bases) do
    if base and base ~= "" then
      local low = base:lower()
      if path_index[low] then return path_index[low] end

      local norm = clean_name(base)
      if norm ~= "" and path_index_norm[norm] then return path_index_norm[norm] end

      -- Cache keys may omit an extension (AU names) - try the common ones.
      if not PLUGIN_EXTENSIONS[low:match("%.([%w]+)$")] then
        for _, ext in ipairs({ ".vst3", ".dll", ".clap", ".component", ".vst" }) do
          if path_index[low .. ext] then return path_index[low .. ext] end
          local norm_ext = clean_name(base .. ext)
          if norm_ext ~= "" and path_index_norm[norm_ext] then return path_index_norm[norm_ext] end
        end
      end
    end
  end

  return nil
end

-- Main scan: the installed FX list from REAPER, enriched by cache data
function PluginScanner.scan_all_plugins(custom_snapshot_path)
  local Config = require("modules.config")
  local custom_thumbs = Config.get_custom_thumbnails()

  -- A rescan must notice folders and plugin files created since the last run
  path_index = nil
  path_index_norm = nil
  path_index_dirs = nil

  local res_path = reaper.GetResourcePath()
  local snapshot_dirs = PluginScanner.get_cubase_snapshot_paths(custom_snapshot_path)
  local snapshot_map = PluginScanner.scan_snapshots(snapshot_dirs)

  -- Load REAPER's official fxtags database
  local fxtag_cats, fxtag_vendors = load_reaper_fx_tags(res_path)

  -- Load cache rows for the current platform only
  local records = {}
  parse_vst_cache(res_path, records, fxtag_vendors)
  parse_au_cache(res_path, records, fxtag_vendors)
  parse_clap_cache(res_path, records, fxtag_vendors)

  local records_index = build_record_index(records)

  local plugins, scan_info = build_plugins_from_installed(records, records_index, fxtag_cats, fxtag_vendors)
  if not plugins then
    plugins, scan_info = build_plugins_from_cache(records, fxtag_cats, fxtag_vendors)
  end

  -- Enrich with snapshots before user overrides
  for _, p in ipairs(plugins) do
    p.default_snapshot = find_snapshot(snapshot_map, p.full_name, p.name, p.vendor, p.guid)
    p.snapshot_path = p.default_snapshot
  end

  local custom_categories = Config.get_custom_categories()
  local removed_categories = Config.get_removed_categories()
  local hidden_plugins = Config.get_hidden_plugins()

  -- Apply user custom categories, removed categories, hidden states, and collect unique vendors
  local vendor_map = {}
  for _, p in ipairs(plugins) do
    if not p.categories then
      p.categories = { [p.category or "Utilities"] = true }
    end

    -- Check custom category additions
    local c_cats = custom_categories[p.ident] or (p.uid and custom_categories[p.uid]) or custom_categories[p.full_name]
    if c_cats then
      for cat in pairs(c_cats) do
        p.categories[cat] = true
      end
    end

    -- Check category removals
    local r_cats = removed_categories[p.ident] or (p.uid and removed_categories[p.uid]) or removed_categories[p.full_name]
    if r_cats then
      for cat in pairs(r_cats) do
        p.categories[cat] = nil
      end
    end

    -- Set primary category for display
    local cat_keys = {}
    for c in pairs(p.categories) do table.insert(cat_keys, c) end
    if #cat_keys > 0 then
      p.category = cat_keys[1]
    else
      p.category = "Utilities"
      p.categories["Utilities"] = true
    end

    -- Custom thumbnails win, but only if the file still exists (paths may be
    -- imported from another computer)
    local c_thumb = custom_thumbs[p.ident] or (p.uid and custom_thumbs[p.uid]) or custom_thumbs[p.full_name]
    if c_thumb and c_thumb ~= "" and file_exists(c_thumb) then
      p.snapshot_path = c_thumb
    end

    if hidden_plugins[p.ident] or (p.uid and hidden_plugins[p.uid]) or hidden_plugins[p.full_name] then
      p.is_hidden = true
    end

    if p.vendor and p.vendor ~= "" then
      vendor_map[p.vendor] = true
    end
  end

  local vendor_list = { "All Vendors" }
  for v in pairs(vendor_map) do
    table.insert(vendor_list, v)
  end
  table.sort(vendor_list, function(a, b)
    if a == "All Vendors" then return true end
    if b == "All Vendors" then return false end
    return a:lower() < b:lower()
  end)

  scan_info.total = #plugins
  scan_info.snapshot_dirs = #snapshot_dirs
  return plugins, snapshot_dirs, vendor_list, scan_info
end

return PluginScanner
