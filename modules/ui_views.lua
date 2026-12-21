-- Module: modules/ui_views.lua
-- Main UI layout, search, filters, category/vendor combos, single-column responsive grid layout, multi-selection, drag & drop, context menus, custom categories, backups, and About modal.

local UIViews = {}

local UITheme = require("modules.ui_theme")
local Config = require("modules.config")
local TextureManager = require("modules.texture_manager")
local PluginScanner = require("modules.plugin_scanner")

local is_windows = reaper.GetOS():sub(1, 3) == "Win"

local function file_exists(path)
  if not path or path == "" then return false end
  local f = io.open(path, "r")
  if f then f:close() return true end
  return false
end

local function file_size(path)
  local f = io.open(path, "rb")
  if not f then return 0 end
  local size = f:seek("end") or 0
  f:close()
  return size
end

-- Directory of this module, so helpers work no matter where the script is
-- installed (the old code had hard-coded /Users/... paths).
local function module_dir()
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  return src:match("^@?(.*[/\\])") or ""
end

-- Find a helper next to the script or in REAPER/Scripts (legacy location).
local function helper_file(name, legacy_name)
  local resource = reaper.GetResourcePath() .. "/Scripts/"
  if legacy_name and file_exists(resource .. legacy_name) then
    return resource .. legacy_name
  end
  local local_path = module_dir() .. name
  if file_exists(local_path) then return local_path end
  if file_exists(resource .. name) then return resource .. name end
  return nil
end

-- Thumbnail folder: prefer the configured snapshots folder, then the default
local function thumbnails_dir(state)
  local custom = state and state.custom_snapshot_path or ""
  local custom_valid = custom ~= ""
  if custom_valid then
    if is_windows then
      custom_valid = custom:match("^%a:[/\\]") ~= nil or custom:match("^\\\\") ~= nil or custom:match("^//") ~= nil
    else
      custom_valid = custom:sub(1, 1) == "/"
    end
  end
  if custom_valid then
    return custom:gsub("\\", "/"):gsub("/+$", "")
  end
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
  return (home .. "/Documents/Reaper/Thumbnails"):gsub("\\", "/")
end

local function ensure_dir(path)
  if not path or path == "" then return end
  if reaper.APIExists("RecursiveCreateDirectory") then
    reaper.RecursiveCreateDirectory(path, 0)
  end
end

-- ASCII-only filename fragment: avoids Lua io/rename failures with characters
-- outside the Windows ANSI code page.
local function safe_file_part(text)
  local s = (text or ""):gsub("[^%w%-_]+", "_"):gsub("_+", "_"):gsub("^_", ""):gsub("_$", "")
  if s == "" then s = "plugin" end
  return s
end

local function run_command(cmd)
  local handle = io.popen(cmd)
  if not handle then return "" end
  local out = handle:read("*a") or ""
  handle:close()
  return out
end

local BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64_encode(data)
  local out = {}
  local i = 1
  while i <= #data do
    local b1 = data:byte(i) or 0
    local b2 = data:byte(i + 1) or 0
    local b3 = data:byte(i + 2) or 0
    local n = b1 * 65536 + b2 * 256 + b3
    local c1 = math.floor(n / 262144) % 64
    local c2 = math.floor(n / 4096) % 64
    local c3 = math.floor(n / 64) % 64
    local c4 = n % 64
    out[#out + 1] = BASE64_ALPHABET:sub(c1 + 1, c1 + 1)
    out[#out + 1] = BASE64_ALPHABET:sub(c2 + 1, c2 + 1)
    out[#out + 1] = (i + 1 <= #data) and BASE64_ALPHABET:sub(c3 + 1, c3 + 1) or "="
    out[#out + 1] = (i + 2 <= #data) and BASE64_ALPHABET:sub(c4 + 1, c4 + 1) or "="
    i = i + 3
  end
  return table.concat(out)
end

-- Run a PowerShell script safely (no cmd.exe quote juggling). -EncodedCommand
-- takes UTF-16LE base64, which also keeps non-ASCII paths intact.
local function powershell_encoded(script)
  local utf16 = script:gsub(".", function(ch)
    return ch .. "\0"
  end)
  return 'powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand ' .. base64_encode(utf16)
end

local function trim_output(text)
  return (text or ""):gsub("^\239\187\191", ""):match("^%s*(.-)%s*$") or ""
end

local function shell_path(path)
  -- Strip characters that would break a cmd.exe quoted argument.
  return (path or ""):gsub('"', "")
end

local function url_encode(text)
  return (tostring(text or ""):gsub("[^%w%-%._~]", function(ch)
    return string.format("%%%02X", ch:byte())
  end))
end

local python_command = nil
-- Return a usable Python 3 command line prefix, or nil.
local function get_python_command()
  if python_command ~= nil then
    return python_command ~= false and python_command or nil
  end

  local candidates = { "py -3", "python", "python3" }
  if not is_windows then
    candidates = { "/usr/bin/python3", "python3", "python" }
  end

  local devnull = is_windows and "2>nul" or "2>/dev/null"
  for _, cmd in ipairs(candidates) do
    local out = run_command(cmd .. ' -c "import sys; print(sys.version_info[0])" ' .. devnull)
    if trim_output(out) == "3" then
      python_command = cmd
      return cmd
    end
  end

  python_command = false
  return nil
end

-- Keep old full-name overrides readable, but new assignments belong to one format.
local function assign_snapshot(plugin, state, path)
  Config.save_custom_thumbnail(plugin.ident, path or "")
  if not path and plugin.full_name then
    Config.save_custom_thumbnail(plugin.full_name, "")
  end
  TextureManager.invalidate(path)
  for _, item in ipairs(state.plugins) do
    if item.ident == plugin.ident then
      item.snapshot_path = path or item.default_snapshot
    end
  end
end

local function set_status(state, message, seconds)
  if not state then return end
  state.status_message = message
  state.status_message_until = reaper.time_precise() + (seconds or 6)
end

-- Defined below; forward declaration so the settings import can call it.
local rescan_plugins

-- Open URL in OS default web browser
local function open_url(url)
  if not url or url == "" then return end
  local os_name = reaper.GetOS()
  if os_name:sub(1, 3) == "Win" then
    os.execute('start "" "' .. url .. '"')
  elseif os_name:find("OSX") or os_name:lower():find("mac") then
    os.execute('open "' .. url .. '"')
  else
    os.execute('xdg-open "' .. url .. '" >/dev/null 2>&1 &')
  end
end

-- Native Folder Picker Dialog
local function browse_for_custom_folder(state)
  local os_name = reaper.GetOS()
  local folder = ""

  if reaper.APIExists("JS_Dialog_BrowseForFolder") then
    local retval, user_folder = reaper.JS_Dialog_BrowseForFolder("Select Custom Snapshots Folder", state.custom_snapshot_path or "")
    if retval == 1 and user_folder and user_folder ~= "" then
      folder = user_folder
    end
  elseif is_windows then
    local ps_script = [[
      Add-Type -AssemblyName System.Windows.Forms
      $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
      if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Write-Output $dialog.SelectedPath
      }
    ]]
    folder = run_command(powershell_encoded(ps_script))
  else
    local cmd = '/usr/bin/osascript -e \'POSIX path of (choose folder with prompt "Select Custom Snapshots Directory")\''
    local handle = io.popen(cmd)
    if handle then
      folder = handle:read("*a") or ""
      handle:close()
    end
  end

  folder = folder:match("^%s*(.-)%s*$")
  if folder ~= "" then
    state.custom_snapshot_path = folder
    Config.save_custom_snapshot_path(folder)
    rescan_plugins(state)
  end
end

-- Backup / Export all ExtState settings to a user specified file
local function export_settings_dialog(state)
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
  local dest = home .. "/Documents/ReaPrettyBrowser_Backup.txt"
  
  local os_name = reaper.GetOS()
  if os_name:sub(1, 3) == "Win" then
    local ps_script = [[
      Add-Type -AssemblyName System.Windows.Forms
      $dialog = New-Object System.Windows.Forms.SaveFileDialog
      $dialog.Filter = "Text Files (*.txt)|*.txt|All Files (*.*)|*.*"
      $dialog.FileName = "ReaPrettyBrowser_Backup.txt"
      if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Write-Output $dialog.FileName
      }
    ]]
    local picked = trim_output(run_command(powershell_encoded(ps_script)))
    if picked ~= "" then dest = picked end
  else
    local cmd = '/usr/bin/osascript -e \'POSIX path of (choose file name with prompt "Export All Settings Backup" default name "ReaPrettyBrowser_Backup.txt")\''
    local handle = io.popen(cmd)
    if handle then
      local picked = handle:read("*a") or ""
      handle:close()
      picked = picked:match("^%s*(.-)%s*$")
      if picked ~= "" then dest = picked end
    end
  end

  if Config.export_all_settings(dest) then
    set_status(state, "✅ Settings exported to: " .. dest, 7)
  end
end

-- Import / Restore all ExtState settings from a user specified backup file
local function import_settings_dialog(state)
  local os_name = reaper.GetOS()
  local src = ""

  if os_name:sub(1, 3) == "Win" then
    local ps_script = [[
      Add-Type -AssemblyName System.Windows.Forms
      $dialog = New-Object System.Windows.Forms.OpenFileDialog
      $dialog.Filter = "Text Files (*.txt)|*.txt|All Files (*.*)|*.*"
      if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Write-Output $dialog.FileName
      }
    ]]
    src = trim_output(run_command(powershell_encoded(ps_script)))
  else
    local cmd = '/usr/bin/osascript -e \'POSIX path of (choose file with prompt "Select ReaPrettyBrowser Backup File")\''
    local handle = io.popen(cmd)
    if handle then
      src = handle:read("*a") or ""
      handle:close()
    end
  end

  src = src:match("^%s*(.-)%s*$")
  if src ~= "" and Config.import_all_settings(src) then
    state.favorites = Config.get_favorites()
    rescan_plugins(state)
    set_status(state, "✅ Settings restored from: " .. src, 7)
  end
end

-- Helper to get full list of available categories (Standard + User Created)
local function get_all_category_options(include_all_option)
  local list = {}
  if include_all_option then
    table.insert(list, "All Categories")
  end
  local std = {
    "Instruments", "Compressors", "EQ & Filters",
    "Reverbs", "Delays", "Modulation", "Distortion", "Pitch & Vocal", "Utilities"
  }
  for _, s in ipairs(std) do
    table.insert(list, s)
  end

  local user_cats = Config.get_user_category_list()
  for _, u_cat in ipairs(user_cats) do
    local exists = false
    for _, item in ipairs(list) do
      if item:lower() == u_cat:lower() then exists = true break end
    end
    if not exists then table.insert(list, u_cat) end
  end

  return list
end

-- Re-read REAPER's installed plugins, caches, snapshots and user overrides.
function rescan_plugins(state)
  state.custom_snapshot_path = Config.get_custom_snapshot_path()
  local plugins, dirs, vendors, info = PluginScanner.scan_all_plugins(state.custom_snapshot_path)
  python_command = nil

  state.filtered = nil
  state.plugins = plugins
  state.snapshot_dirs = dirs
  state.vendor_list = vendors
  state.selected_plugins = {}
  state.selected_plugin = nil
  state.last_clicked_plugin = nil
  state.context_plugin = nil
  state.assign_group_plugin = nil

  -- The previously selected vendor may no longer exist after a rescan
  local vendor_exists = false
  for _, vendor in ipairs(vendors) do
    if vendor == state.selected_vendor then vendor_exists = true break end
  end
  if not vendor_exists then
    state.selected_vendor = "All Vendors"
    Config.save_filters(state)
  end

  TextureManager.reset()

  local suffix = (info and info.source == "cache") and " (cache fallback)" or ""
  set_status(state, string.format("🔄 Rescanned: %d plugins%s", #plugins, suffix), 6)
  return info
end

local FX = require("modules.fx_actions")

local function hwnd_to_number_string(hwnd)
  if reaper.JS_Window_AddressFromHandle then
    return string.format("%.0f", reaper.JS_Window_AddressFromHandle(hwnd))
  end
  local text = tostring(hwnd)
  local hex = text:match("0x(%x+)") or text:match("userdata:%s*(%x+)$")
  if hex then
    return tostring(tonumber(hex, 16) or 0)
  end
  return text:match("%d+")
end

-- Keep generated files out of the automatic snapshot matcher.
local function thumbnail_paths(plugin, state)
  local dir = thumbnails_dir(state) .. "/.ReaPrettyBrowser"
  ensure_dir(dir)
  local hash = 0
  for i = 1, #plugin.ident do
    hash = (hash * 31 + plugin.ident:byte(i)) & 0xffffffff
  end
  local stem = dir .. "/" .. safe_file_part(plugin.name):sub(1, 70) .. string.format("_%08x", hash)
  return stem .. ".png", stem .. reaper.genGuid() .. ".new.png"
end

local function commit_capture(temp_path, dest_path)
  local file = io.open(temp_path, "rb")
  if not file then return nil end
  local signature = file:read(8)
  local size = file:seek("end")
  local tail = size and size >= 20 and file:seek("end", -12) and file:read(12)
  file:close()
  if signature ~= "\137PNG\r\n\26\n" or tail ~= "\0\0\0\0IEND\174B\96\130" then
    os.remove(temp_path)
    return nil
  end
  local backup = temp_path .. ".bak"
  local existing = file_exists(dest_path)
  if existing and not os.rename(dest_path, backup) then return nil end
  if not os.rename(temp_path, dest_path) then
    if existing then os.rename(backup, dest_path) end
    return nil
  end
  if existing then os.remove(backup) end
  return dest_path
end

local function capture_plugin_screenshot(plugin, state, choice)
  if state.capture then return end
  if not is_windows and not reaper.JS_Window_GetTitle then
    set_status(state, "Install js_ReaScriptAPI to target the FX window on macOS.", 7)
    return
  end
  local job, choices = FX.prepare_capture(plugin, choice)
  if choices then
    state.capture_choices = choices
    state.capture_target = plugin
    return
  end
  if not job then
    set_status(state, "Could not open " .. plugin.name .. " for capture.", 7)
    return
  end
  state.capture = job
  job.started = reaper.time_precise()
  job.dest, job.temp = thumbnail_paths(plugin, state)
  set_status(state, "Capturing " .. plugin.name .. "...", 15)
end

function UIViews.cancel_capture(state)
  local job = state.capture
  if not job then return end
  state.capture = nil
  FX.finish_capture(job)
  if job.temp then
    os.remove(job.temp)
    os.remove(job.temp .. ".error")
    os.remove(job.temp .. ".part")
  end
end

-- SWELL places the editor in a full-width child directly below the preset bar.
local function mac_editor_height(hwnd, left, right, top, bottom)
  local client_height = math.abs(top - bottom)
  if not reaper.JS_Window_ListAllChild then return client_height end
  local _, children = reaper.JS_Window_ListAllChild(hwnd)
  for address in (children or ""):gmatch("[^,]+") do
    local child = reaper.JS_Window_HandleFromAddress(tonumber(address))
    if child then
      local ok, x, y, x2, y2 = reaper.JS_Window_GetRect(child)
      if ok and x == left and x2 == right and y2 == bottom then
        local toolbar = top - y
        if toolbar >= 16 and toolbar <= 48 then return client_height - toolbar end
      end
    end
  end
  return client_height
end

local function poll_capture(state)
  local job = state.capture
  if not job then return end
  local hwnd, reason = FX.capture_window(job)
  if reason or (job.launched and hwnd ~= job.hwnd) then
    UIViews.cancel_capture(state)
    set_status(state, reason or "Capture cancelled", 5)
    return
  end
  local now = reaper.time_precise()
  if not hwnd then job.hwnd = nil end
  if hwnd and hwnd ~= job.hwnd then
    job.hwnd, job.ready = hwnd, now + 0.85
    if reaper.JS_Window_SetForeground then reaper.JS_Window_SetForeground(hwnd) end
  end
  if now - job.started > 12 then
    UIViews.cancel_capture(state)
    set_status(state, "Capture timed out. Check the FX window and try again.", 7)
    return
  end
  if not hwnd or now < job.ready then return end

  local result = "Missing capture helper"
  if is_windows then
    if not job.launched then
      local script = helper_file("capture_plugin_window.ps1")
      local handle = hwnd_to_number_string(hwnd)
      if script and handle then
        local cmd = string.format('powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%s" "%s" "%s"',
          script, handle, job.temp:gsub("/", "\\"))
        reaper.ExecProcess(cmd, -2)
        job.launched = true
        return
      end
    elseif file_exists(job.temp) then
      result = "SUCCESS"
    else
      local failure = io.open(job.temp .. ".error", "rb")
      if not failure then return end
      result = failure:read("*a")
      failure:close()
    end
  else
    local script = helper_file("capture_plugin_gui.py")
    local python = get_python_command()
    local title = reaper.JS_Window_GetTitle(hwnd)
    local ok, left, top, right, bottom = reaper.JS_Window_GetRect(hwnd)
    local client, _, client_top, _, client_bottom = reaper.JS_Window_GetClientRect(hwnd)
    if script and python and title and title ~= "" and ok and client then
      local function quote(arg) return "'" .. arg:gsub("'", "'\\''") .. "'" end
      local bounds = string.format(" %d %d %d %d", left, right - left, math.abs(top - bottom),
        mac_editor_height(hwnd, left, right, client_top, client_bottom))
      result = trim_output(run_command(python .. " -B " .. quote(script) .. " " .. quote(job.temp) .. " " .. quote(title) .. bounds))
    elseif not python then
      result = "Python 3 was not found"
    else
      result = "Could not read the FX window bounds"
    end
  end
  local path = result == "SUCCESS" and commit_capture(job.temp, job.dest)
  UIViews.cancel_capture(state)
  if path then
    assign_snapshot(job.plugin, state, path)
    set_status(state, "Captured " .. job.plugin.name, 5)
  else
    if result == "SUCCESS" or result == "" then result = "Could not save PNG" end
    set_status(state, "Capture failed: " .. result, 7)
  end
end

function UIViews.update(state)
  local ok, err = pcall(poll_capture, state)
  if not ok then
    UIViews.cancel_capture(state)
    set_status(state, tostring(err), 8)
  end
end

-- Save image from OS Clipboard to plugin snapshot
local function paste_thumbnail_from_clipboard(plugin, state)
  if not plugin then return end

  local dest_path, temp_path = thumbnail_paths(plugin, state)

  local result = "NO_HELPER"
  local ok = false

  if is_windows then
    local script = helper_file("save_clipboard_image.ps1")
    if script then
      result = trim_output(run_command(string.format(
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%s" "%s"',
        shell_path(script), shell_path(temp_path:gsub("/", "\\"))
      )))
      ok = (result == "SUCCESS" and file_exists(temp_path) and file_size(temp_path) > 1000)
    end
  else
    local script = helper_file("get_clipboard_mac.applescript", "ReaPrettyBrowser_paste_clip.applescript")
    if script then
      result = trim_output(run_command(string.format('/usr/bin/osascript "%s" "%s"', shell_path(script), shell_path(temp_path))))
      ok = (result == "SUCCESS" and file_exists(temp_path) and file_size(temp_path) > 1000)
    end
  end

  if ok then
    local final_path = commit_capture(temp_path, dest_path)
    if final_path then
      assign_snapshot(plugin, state, final_path)
      set_status(state, "✅ Thumbnail pasted for " .. (plugin.name or "plugin"), 5)
      return
    end
  end

  os.remove(temp_path)
  state.clipboard_error_plugin = plugin
  if result == "NO_HELPER" then
    state.clipboard_error_message = "The clipboard helper script was not found next to ReaPrettyBrowser."
  elseif result == "NO_IMAGE" then
    state.clipboard_error_message = "The clipboard does not contain an image."
  else
    state.clipboard_error_message = "Could not read an image from the clipboard (" .. (result ~= "" and result or "no response") .. ")."
  end
  state.trigger_open_no_clipboard_img_popup = true
end

-- Build a Google Images search URL (works without Python, opens in browser)
local function google_images_url(plugin)
  local name = plugin and (plugin.full_name or plugin.name) or ""
  local vendor = plugin and plugin.vendor or ""
  local query = trim_output(name .. " " .. (vendor ~= "" and vendor ~= "Unknown" and vendor or "") .. " plugin GUI")
  return "https://www.google.com/search?tbm=isch&q=" .. url_encode(query)
end

local function google_search_error(state, plugin, message, query_url)
  state.google_search_error_plugin = plugin
  state.google_search_error_message = message
  state.google_search_query_url = query_url or google_images_url(plugin)
  state.trigger_open_no_google_img_popup = true
  set_status(state, "❌ Image search failed", 6)
end

-- Consume a finished background search, if its JSON output has appeared.
local function poll_google_search(state)
  local job = state.google_search_job
  if not job then return end

  if file_exists(job.out_file) and file_size(job.out_file) > 0 then
    local f = io.open(job.out_file, "rb")
    local result = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(job.out_file)
    state.google_search_job = nil

    local candidates = {}
    for item_path in result:gmatch('"path"%s*:%s*"([^"]+)"') do
      if file_exists(item_path) then
        table.insert(candidates, item_path)
      end
    end

    if #candidates > 0 then
      state.google_search_candidates = candidates
      state.google_search_target_plugin = job.plugin
      state.trigger_open_google_preview_modal = true
      TextureManager.reset()
      set_status(state, string.format("🌐 Found %d candidate images", #candidates), 5)
    else
      local error_text = result:match('"error"%s*:%s*"([^"]*)"')
      if not error_text or error_text == "" then
        error_text = trim_output(result) == "" and "The search script returned no data." or "No usable images were found."
      end
      google_search_error(state, job.plugin, error_text:gsub("\\n", " "))
    end
    return
  end

  if reaper.time_precise() - job.started > 60 then
    state.google_search_job = nil
    google_search_error(state, job.plugin, "Image search timed out. Try again or search in the browser.")
  end
end

-- Search for plugin thumbnail images in the background, then open the candidate modal.
local function search_google_thumbnail(plugin, state)
  if not plugin then return end

  if state.google_search_job then
    set_status(state, "🌐 An image search is already running...", 4)
    return
  end

  local cand_dir = thumbnails_dir(state) .. "/Candidates"
  ensure_dir(cand_dir)

  local script_py = helper_file("download_google_thumbnail.py", "ReaPrettyBrowser_download_google.py")
  local python = get_python_command()

  if not script_py or not python then
    google_search_error(state, plugin, "Python 3 was not found. Use the browser search instead.")
    return
  end

  local function arg_safe(value)
    return (tostring(value or ""):gsub('"', ""):gsub("[%%\r\n]", " "))
  end

  local out_file = string.format("%s/search_%d.json", cand_dir, math.floor(reaper.time_precise() * 1000))
  os.remove(out_file)

  local p_name = arg_safe(plugin.full_name or plugin.name or "")
  local p_vendor = arg_safe(plugin.vendor or "Unknown")

  -- Detached process: REAPER must stay responsive while the network work runs.
  -- Prefer pythonw/pyw on Windows so no console window flashes.
  local launch = python
  if is_windows then
    if python == "py -3" then
      if trim_output(run_command("where pyw 2>nul")) ~= "" then
        launch = "pyw -3"
      end
    elseif python == "python" then
      if trim_output(run_command("where pythonw 2>nul")) ~= "" then
        launch = "pythonw"
      end
    end
  end

  local cmd = string.format('%s -B "%s" "%s" "%s" --search-all "%s" --out "%s"',
    launch, shell_path(script_py), p_name, p_vendor, shell_path(cand_dir), shell_path(out_file))

  local handle
  if is_windows then
    handle = io.popen('start "" /B ' .. cmd .. ' > nul 2>&1')
  else
    handle = io.popen('(' .. cmd .. ' >/dev/null 2>&1 &)')
  end

  if not handle then
    google_search_error(state, plugin, "Could not start the image search process.")
    return
  end
  handle:close()

  state.google_search_job = {
    plugin = plugin,
    out_file = out_file,
    started = reaper.time_precise(),
  }
  set_status(state, "🌐 Searching images in the background...", 90)
end

-- Open folder in OS File Explorer / Finder
local function open_in_explorer(folder_path, select_file)
  if not folder_path or folder_path == "" then return end
  if is_windows then
    local win_path = shell_path(folder_path:gsub("/", "\\"))
    if select_file then
      os.execute('explorer /select,"' .. win_path .. '"')
    else
      os.execute('explorer "' .. win_path .. '"')
    end
  elseif reaper.GetOS():find("OSX") or reaper.GetOS():lower():find("mac") then
    local mac_path = shell_path(folder_path)
    if select_file then
      os.execute('open -R "' .. mac_path .. '"')
    else
      os.execute('open "' .. mac_path .. '"')
    end
  else
    local linux_path = shell_path(folder_path)
    if select_file then
      os.execute('xdg-open "' .. (linux_path:match("^(.*)[/\\]") or linux_path) .. '" >/dev/null 2>&1 &')
    else
      os.execute('xdg-open "' .. linux_path .. '" >/dev/null 2>&1 &')
    end
  end
end

-- Reveal the actual plugin file on disk. Never invents a folder: if the file
-- cannot be located the user gets a clear message instead.
local function reveal_plugin_in_explorer(plugin, state)
  if not plugin then return end

  local path = PluginScanner.resolve_plugin_path(plugin)
  if path and path ~= "" then
    open_in_explorer(path, true)
  else
    set_status(state, "❌ Plugin file not found on disk: " .. (plugin.full_name or plugin.name or "unknown"), 8)
  end
end

-- Helper to get ordered list of selected plugins
local function get_selected_plugin_list(state, filtered)
  local list = {}
  local set = state.selected_plugins or {}

  if filtered then
    for _, p in ipairs(filtered) do
      local p_key = p.uid or p.ident
      if set[p_key] then
        table.insert(list, p)
      end
    end
  end

  if #list == 0 then
    local target = state.context_plugin or state.assign_group_plugin or state.selected_plugin
    if target then
      table.insert(list, target)
    end
  end

  return list
end

local function insert_selected_plugins(state, filtered, target_track)
  local list = get_selected_plugin_list(state, filtered)
  if #list == 0 then return end

  local err = FX.insert(list, target_track or reaper.GetSelectedTrack(0, 0))
  if err then set_status(state, err, 8) end
end

function UIViews.draw_toolbar(ctx, state)
  local avail_w = reaper.ImGui_GetContentRegionAvail(ctx)
  local is_narrow = avail_w < 640
  local cat_options = get_all_category_options(true)

  if is_narrow then
    -- Responsive Vertical Layout for Narrow Docker Panel
    -- 1. Search Bar (Full width)
    reaper.ImGui_PushItemWidth(ctx, -1)
    local changed, search_txt = reaper.ImGui_InputTextWithHint(ctx, "##SearchPlugins", "🔍 Search plugins...", state.search_query)
    if changed then
      state.search_query = search_txt
      Config.save_filters(state)
    end
    state.is_search_active = reaper.ImGui_IsItemActive(ctx)
    reaper.ImGui_PopItemWidth(ctx)

    -- 2. Category & Vendor Dropdowns (2 columns at 50% width)
    local half_w = math.max(90, (avail_w - 6) * 0.5)
    reaper.ImGui_PushItemWidth(ctx, half_w)
    if reaper.ImGui_BeginCombo(ctx, "##CategoryCombo", state.selected_category or "All Categories") then
      for _, cat in ipairs(cat_options) do
        local is_selected = (state.selected_category == cat)
        if reaper.ImGui_Selectable(ctx, cat, is_selected) then
          state.selected_category = cat
          Config.save_filters(state)
        end
      end
      reaper.ImGui_EndCombo(ctx)
    end
    reaper.ImGui_PopItemWidth(ctx)

    reaper.ImGui_SameLine(ctx, 0, 6)

    reaper.ImGui_PushItemWidth(ctx, half_w)
    if reaper.ImGui_BeginCombo(ctx, "##VendorCombo", state.selected_vendor or "All Vendors") then
      if state.vendor_list then
        for _, v in ipairs(state.vendor_list) do
          local is_selected = (state.selected_vendor == v)
          if reaper.ImGui_Selectable(ctx, v, is_selected) then
            state.selected_vendor = v
            Config.save_filters(state)
          end
        end
      end
      reaper.ImGui_EndCombo(ctx)
    end
    reaper.ImGui_PopItemWidth(ctx)

    -- 3. Format Tabs & Snapshots / About Buttons
    local categories = { "All", "Fav", "VST3", "VST", "AU", "CLAP" }
    for _, cat in ipairs(categories) do
      local target_cat = (cat == "Fav" and "Favorites" or cat)
      local is_active = (state.active_category == target_cat)
      if is_active then
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Button(), UITheme.COLORS.HeaderActive)
      end
      
      if reaper.ImGui_Button(ctx, cat) then
        state.active_category = target_cat
        Config.save_filters(state)
      end

      if is_active then
        reaper.ImGui_PopStyleColor(ctx)
      end
      reaper.ImGui_SameLine(ctx)
    end

    if reaper.ImGui_Button(ctx, "⚙️ Settings...") then
      reaper.ImGui_OpenPopup(ctx, "SettingsPopup")
    end
    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "🔄") then
      rescan_plugins(state)
    end
    if reaper.ImGui_IsItemHovered(ctx) then
      reaper.ImGui_SetTooltip(ctx, "Rescan installed plugins and snapshots")
    end
    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "ℹ️ About") then
      reaper.ImGui_OpenPopup(ctx, "AboutPopup")
    end

  else
    -- Wide Horizontal Layout
    reaper.ImGui_PushItemWidth(ctx, 180)
    local changed, search_txt = reaper.ImGui_InputTextWithHint(ctx, "##SearchPlugins", "🔍 Search plugins...", state.search_query)
    if changed then
      state.search_query = search_txt
      Config.save_filters(state)
    end
    state.is_search_active = reaper.ImGui_IsItemActive(ctx)
    reaper.ImGui_PopItemWidth(ctx)

    reaper.ImGui_SameLine(ctx)

    reaper.ImGui_PushItemWidth(ctx, 130)
    if reaper.ImGui_BeginCombo(ctx, "##CategoryCombo", state.selected_category or "All Categories") then
      for _, cat in ipairs(cat_options) do
        local is_selected = (state.selected_category == cat)
        if reaper.ImGui_Selectable(ctx, cat, is_selected) then
          state.selected_category = cat
          Config.save_filters(state)
        end
      end
      reaper.ImGui_EndCombo(ctx)
    end
    reaper.ImGui_PopItemWidth(ctx)

    reaper.ImGui_SameLine(ctx)

    reaper.ImGui_PushItemWidth(ctx, 130)
    if reaper.ImGui_BeginCombo(ctx, "##VendorCombo", state.selected_vendor or "All Vendors") then
      if state.vendor_list then
        for _, v in ipairs(state.vendor_list) do
          local is_selected = (state.selected_vendor == v)
          if reaper.ImGui_Selectable(ctx, v, is_selected) then
            state.selected_vendor = v
            Config.save_filters(state)
          end
        end
      end
      reaper.ImGui_EndCombo(ctx)
    end
    reaper.ImGui_PopItemWidth(ctx)

    reaper.ImGui_SameLine(ctx)

    local categories = { "All", "Favorites", "VST3", "VST", "AU", "CLAP" }
    for _, cat in ipairs(categories) do
      local is_active = (state.active_category == cat)
      if is_active then
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Button(), UITheme.COLORS.HeaderActive)
      end
      
      if reaper.ImGui_Button(ctx, cat) then
        state.active_category = cat
        Config.save_filters(state)
      end

      if is_active then
        reaper.ImGui_PopStyleColor(ctx)
      end
      reaper.ImGui_SameLine(ctx)
    end

    if reaper.ImGui_Button(ctx, "⚙️ Settings...") then
      reaper.ImGui_OpenPopup(ctx, "SettingsPopup")
    end

    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "🔄 Rescan") then
      rescan_plugins(state)
    end

    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "ℹ️ About") then
      reaper.ImGui_OpenPopup(ctx, "AboutPopup")
    end
  end

  -- Common Settings Popup Modal
  if reaper.ImGui_BeginPopup(ctx, "SettingsPopup") then
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "⚙️ ReaPrettyBrowser Settings")
    reaper.ImGui_Separator(ctx)
    
    reaper.ImGui_Text(ctx, "Custom Snapshots Path:")
    reaper.ImGui_PushItemWidth(ctx, 280)
    local path_changed, new_path = reaper.ImGui_InputText(ctx, "##CustomSnapPath", state.custom_snapshot_path or "")
    if path_changed then
      state.custom_snapshot_path = new_path
      Config.save_custom_snapshot_path(new_path)
    end
    reaper.ImGui_PopItemWidth(ctx)

    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "Browse...") then
      browse_for_custom_folder(state)
    end

    if reaper.ImGui_Button(ctx, "🔄 Rescan Plugins & Snapshots") then
      rescan_plugins(state)
      reaper.ImGui_CloseCurrentPopup(ctx)
    end

    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "👁️ Unhide All Hidden") then
      Config.unhide_all()
      for _, p in ipairs(state.plugins) do
        state.filtered = nil
        p.is_hidden = nil
      end
    end

    reaper.ImGui_Separator(ctx)
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "Backup & Restore All Settings:")
    if reaper.ImGui_Button(ctx, "💾 Export All Settings...") then
      export_settings_dialog(state)
    end

    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_Button(ctx, "📥 Restore Settings...") then
      import_settings_dialog(state)
    end

    reaper.ImGui_Separator(ctx)
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.TextMuted, "Auto-scanned folders:")
    for _, dir in ipairs(state.snapshot_dirs) do
      reaper.ImGui_BulletText(ctx, dir)
    end

    reaper.ImGui_EndPopup(ctx)
  end

  -- About Popup attached directly under About button
  if reaper.ImGui_BeginPopup(ctx, "AboutPopup") then
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "ReaPrettyBrowser by Ilya Orange")
    reaper.ImGui_Separator(ctx)
    reaper.ImGui_Spacing(ctx)

    local links = {
      { label = "🌐 ilyaorange.gumroad.com", url = "https://ilyaorange.gumroad.com" },
      { label = "🎵 ilyaorange.bandcamp.com", url = "https://ilyaorange.bandcamp.com" },
      { label = "🎶 naukograd.bandcamp.com", url = "https://naukograd.bandcamp.com" },
      { label = "☕ support: paypal.com/paypalme/ilyaorange303", url = "https://paypal.com/paypalme/ilyaorange303" },
    }

    for _, item in ipairs(links) do
      if reaper.ImGui_Selectable(ctx, item.label) then
        open_url(item.url)
      end
      if reaper.ImGui_IsItemHovered(ctx) then
        reaper.ImGui_SetTooltip(ctx, "Click to open " .. item.url)
      end
    end

    reaper.ImGui_EndPopup(ctx)
  end
end

local function filtered_plugins(state)
  local key = table.concat({state.search_query, state.active_category, state.selected_category, state.selected_vendor}, "\0")
  if state.filter_key == key and state.filtered then return state.filtered end
  local filtered = {}
  local query = state.search_query:lower()

  for _, p in ipairs(state.plugins) do
    local matches_format = true
    if state.active_category == "Favorites" then
      matches_format = state.favorites[p.ident] == true
    elseif state.active_category ~= "All" then
      matches_format = (p.type == state.active_category)
    end

    local matches_category = true
    if state.selected_category and state.selected_category ~= "All Categories" then
      matches_category = (p.categories and p.categories[state.selected_category] == true) or (p.category == state.selected_category)
    end

    local matches_vendor = true
    if state.selected_vendor and state.selected_vendor ~= "All Vendors" then
      matches_vendor = (p.vendor == state.selected_vendor)
    end

    local matches_query = (query == "") or
      p.name:lower():find(query, 1, true) or
      p.vendor:lower():find(query, 1, true) or
      p.category:lower():find(query, 1, true) or
      p.type:lower():find(query, 1, true)

    if not p.is_hidden and matches_format and matches_category and matches_vendor and matches_query then
      table.insert(filtered, p)
    end
  end

  table.sort(filtered, function(a, b)
    if a.vendor ~= b.vendor then
      return a.vendor:lower() < b.vendor:lower()
    end
    return a.name:lower() < b.name:lower()
  end)

  state.filter_key, state.filtered = key, filtered
  return filtered
end

local function visible_cards(ctx, state, filtered)
  if not reaper.ImGui_CreateListClipper then return ipairs(filtered) end
  if not state.clipper then
    state.clipper = reaper.ImGui_CreateListClipper(ctx)
    reaper.ImGui_Attach(ctx, state.clipper)
  end
  local clipper = state.clipper
  reaper.ImGui_ListClipper_Begin(clipper, #filtered)
  local index, last = 0, 0
  return function()
    if index >= last then
      if not reaper.ImGui_ListClipper_Step(clipper) then return end
      index, last = reaper.ImGui_ListClipper_GetDisplayRange(clipper)
    end
    index = index + 1
    return index, filtered[index]
  end
end

local function draw_camera(draw, x, y, hovered, busy)
  local ink = (hovered or busy) and UITheme.COLORS.AccentCyan or 0xEEEEEEFF
  reaper.ImGui_DrawList_AddRectFilled(draw, x, y, x + 30, y + 26, 0x16191DED, 5)
  reaper.ImGui_DrawList_AddRect(draw, x + 6, y + 8, x + 24, y + 20, ink, 3)
  reaper.ImGui_DrawList_AddRectFilled(draw, x + 11, y + 5, x + 19, y + 9, ink, 1)
  reaper.ImGui_DrawList_AddCircle(draw, x + 15, y + 14, 3.5, ink)
end

function UIViews.draw_plugin_grid(ctx, state)
  poll_google_search(state)
  if not reaper.ImGui_IsMouseDown(ctx, 0) then state.camera_pressed = nil end
  if state.dragging_plugins and reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_Escape()) then
    state.drag_cancelled = true
  end

  local child_flags = 0
  if reaper.ImGui_BeginChild(ctx, "PluginGridRegion", 0, -22, child_flags) then
    local avail_w = reaper.ImGui_GetContentRegionAvail(ctx)

    -- Always single column, width auto-scaling with docker width
    local card_w = math.max(120, avail_w)
    local card_h = math.min(500, math.max(160, card_w * 0.55))

    -- Filter & Sort plugins list
    local filtered = filtered_plugins(state)

    -- Keyboard Shortcuts: Cmd+A (Select All) / Esc (Deselect All)
    if not state.is_search_active and reaper.ImGui_IsWindowFocused(ctx, reaper.ImGui_FocusedFlags_ChildWindows()) then
      local is_cmd_down = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Super()) or reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Ctrl())
      
      if is_cmd_down and reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_A()) then
        state.selected_plugins = {}
        for _, p in ipairs(filtered) do
          state.selected_plugins[p.uid or p.ident] = true
        end
      elseif reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_Escape()) then
        state.selected_plugins = {}
      end
    end

    if #filtered == 0 then
      reaper.ImGui_TextColored(ctx, UITheme.COLORS.TextMuted, "No plugins found matching current filter/search criteria.")
    else
      -- Render single-column grid cards
      for i, plugin in visible_cards(ctx, state, filtered) do
        local p_key = plugin.uid or plugin.ident
        reaper.ImGui_PushID(ctx, p_key .. "_" .. i)

        -- Begin Card Group
        local card_start_x, card_start_y = reaper.ImGui_GetCursorScreenPos(ctx)
        
        -- Selectable container card
        local is_fav = state.favorites[plugin.ident] == true
        local is_selected = (state.selected_plugins and state.selected_plugins[p_key] == true)

        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Header(), is_selected and UITheme.COLORS.CardBgSelected or UITheme.COLORS.CardBg)
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_HeaderHovered(), UITheme.COLORS.CardBgHovered)
        
        reaper.ImGui_Selectable(ctx, "##CardSelect", is_selected, reaper.ImGui_SelectableFlags_AllowDoubleClick(), card_w, card_h)

        local camera_x, camera_y = card_start_x + card_w - 36, card_start_y + 5
        local over_camera = reaper.ImGui_IsItemHovered(ctx)
          and reaper.ImGui_IsMouseHoveringRect(ctx, camera_x, camera_y, camera_x + 30, camera_y + 26)
        local clicked = reaper.ImGui_IsItemClicked(ctx, 0)
        if over_camera and clicked then
          state.camera_pressed = true
          capture_plugin_screenshot(plugin, state)
        elseif clicked then
          local is_cmd = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Super()) or reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Ctrl())
          local is_shift = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Shift())

          if not state.selected_plugins then state.selected_plugins = {} end

          if is_cmd then
            state.selected_plugins[p_key] = not state.selected_plugins[p_key]
          elseif is_shift and state.last_clicked_plugin then
            local idx1, idx2 = nil, nil
            for idx, p in ipairs(filtered) do
              if p == state.last_clicked_plugin then idx1 = idx end
              if p == plugin then idx2 = idx end
            end
            if idx1 and idx2 then
              local s_idx, e_idx = math.min(idx1, idx2), math.max(idx1, idx2)
              for k = s_idx, e_idx do
                local item_key = filtered[k].uid or filtered[k].ident
                state.selected_plugins[item_key] = true
              end
            end
          else
            state.selected_plugins = { [p_key] = true }
          end

          state.selected_plugin = plugin
          state.last_clicked_plugin = plugin

          if reaper.ImGui_IsMouseDoubleClicked(ctx, 0) then
            insert_selected_plugins(state, filtered)
          end
        end

        -- Drag & Drop Source (Multi-plugin support)
        if not state.camera_pressed and reaper.ImGui_BeginDragDropSource(ctx, reaper.ImGui_DragDropFlags_None()) then
          local selected_list = get_selected_plugin_list(state, filtered)
          reaper.ImGui_SetDragDropPayload(ctx, "FX_PLUGIN_PAYLOAD", plugin.ident)
          state.dragging_plugins = selected_list
          state.dragging_plugin = plugin
          
          if #selected_list > 1 then
            reaper.ImGui_Text(ctx, string.format("➕ Dragging %d plugins", #selected_list))
          else
            reaper.ImGui_Text(ctx, "➕ Dragging: " .. plugin.name)
          end
          reaper.ImGui_EndDragDropSource(ctx)
        end

        -- Context Menu
        if reaper.ImGui_BeginPopupContextItem(ctx, "PluginContextMenu") then
          if not is_selected then state.selected_plugins = { [p_key] = true } end
          state.context_plugin = plugin
          local selected_list = get_selected_plugin_list(state, filtered)
          local count = #selected_list

          local ins_label = (count > 1) and string.format("➕ Insert %d selected plugins on track", count) or "➕ Insert on selected track"
          if reaper.ImGui_MenuItem(ctx, ins_label) then
            insert_selected_plugins(state, filtered)
          end
          
          local fav_label = (count > 1) and "⭐ Toggle Favorites for selected" or (is_fav and "⭐ Remove from Favorites" or "★ Add to Favorites")
          if reaper.ImGui_MenuItem(ctx, fav_label) then
            for _, p in ipairs(selected_list) do
              state.favorites[p.ident] = not state.favorites[p.ident]
            end
            state.filtered = nil
            Config.save_favorites(state.favorites)
          end
          
          reaper.ImGui_Separator(ctx)
          if reaper.ImGui_MenuItem(ctx, "📸 Capture and assign thumbnail...") then
            capture_plugin_screenshot(plugin, state)
          end

          if reaper.ImGui_MenuItem(ctx, "📋 Paste thumbnail from clipboard") then
            paste_thumbnail_from_clipboard(plugin, state)
          end

          if reaper.ImGui_MenuItem(ctx, "🌐 Find thumbnail on Google...") then
            search_google_thumbnail(plugin, state)
          end

          -- Submenu for Add to Category
          local add_cat_label = (count > 1) and string.format("🏷️ Add to Category (%d selected)", count) or "🏷️ Add to Category"
          if reaper.ImGui_BeginMenu(ctx, add_cat_label) then
            local cat_options = get_all_category_options(false)
            for _, grp in ipairs(cat_options) do
              local is_in_cat = (plugin.categories and plugin.categories[grp] == true)
              if reaper.ImGui_MenuItem(ctx, grp, nil, is_in_cat) then
                state.filtered = nil
                if is_in_cat then
                  -- Toggle off / remove category if already present
                  for _, p in ipairs(selected_list) do
                    Config.remove_category_from_plugin(p.ident, grp)
                    if p.uid then Config.remove_category_from_plugin(p.uid, grp) end
                    if p.full_name then Config.remove_category_from_plugin(p.full_name, grp) end
                    if p.categories then p.categories[grp] = nil end

                    if state and state.plugins then
                      for _, item in ipairs(state.plugins) do
                        if item.ident == p.ident or item.uid == p.uid or item.full_name == p.full_name then
                          if item.categories then item.categories[grp] = nil end
                          if item.category == grp then
                            local next_cat = nil
                            if item.categories then
                              for c in pairs(item.categories) do next_cat = c break end
                            end
                            item.category = next_cat or "Utilities"
                          end
                        end
                      end
                    end
                  end
                else
                  -- Add category
                  for _, p in ipairs(selected_list) do
                    Config.add_category_to_plugin(p.ident, grp)
                    if p.uid then Config.add_category_to_plugin(p.uid, grp) end
                    if p.full_name then Config.add_category_to_plugin(p.full_name, grp) end
                    
                    if not p.categories then p.categories = {} end
                    p.categories[grp] = true
                    p.category = grp

                    if state and state.plugins then
                      for _, item in ipairs(state.plugins) do
                        if item.ident == p.ident or item.uid == p.uid or item.full_name == p.full_name then
                          if not item.categories then item.categories = {} end
                          item.categories[grp] = true
                          item.category = grp
                        end
                      end
                    end
                  end
                end
              end
            end

            reaper.ImGui_Separator(ctx)
            if reaper.ImGui_MenuItem(ctx, "➕ Create new category...") then
              state.assign_group_plugin = plugin
              state.new_category_input = ""
              state.trigger_open_new_cat_modal = true
            end

            reaper.ImGui_EndMenu(ctx)
          end

          if state.selected_category and state.selected_category ~= "All Categories" then
            local rem_cat = state.selected_category
            local rem_label = (count > 1) and string.format("❌ Remove %d selected from '%s'", count, rem_cat) or string.format("❌ Remove from '%s'", rem_cat)
            if reaper.ImGui_MenuItem(ctx, rem_label) then
              state.filtered = nil
              for _, p in ipairs(selected_list) do
                Config.remove_category_from_plugin(p.ident, rem_cat)
                if p.uid then Config.remove_category_from_plugin(p.uid, rem_cat) end
                if p.full_name then Config.remove_category_from_plugin(p.full_name, rem_cat) end

                if p.categories then p.categories[rem_cat] = nil end

                if state and state.plugins then
                  for _, item in ipairs(state.plugins) do
                    if item.ident == p.ident or item.uid == p.uid or item.full_name == p.full_name then
                      if item.categories then item.categories[rem_cat] = nil end
                      if item.category == rem_cat then
                        local next_cat = nil
                        if item.categories then
                          for c in pairs(item.categories) do next_cat = c break end
                        end
                        item.category = next_cat or "Utilities"
                      end
                    end
                  end
                end
              end
            end
          end

          local hide_label = (count > 1) and string.format("👁️ Hide %d selected plugins", count) or "👁️ Hide plugin"
          if reaper.ImGui_MenuItem(ctx, hide_label) then
            for _, p in ipairs(selected_list) do
              Config.hide_plugin(p.ident)
              if p.uid then Config.hide_plugin(p.uid) end
              if p.full_name then Config.hide_plugin(p.full_name) end
              state.filtered = nil
              p.is_hidden = true
            end
          end

          reaper.ImGui_Separator(ctx)

          -- Run As Submenu
          if reaper.ImGui_BeginMenu(ctx, "🖥️ Run as") then
            local current_run_as = Config.get_plugin_run_as(plugin.ident)
            local modes = {
              { label = "Default", val = 0 },
              { label = "In-process (native)", val = 1 },
              { label = "Separate process", val = 2 },
              { label = "Dedicated process", val = 3 },
            }
            for _, m in ipairs(modes) do
              local is_sel = (current_run_as == m.val)
              if reaper.ImGui_MenuItem(ctx, m.label, nil, is_sel) then
                for _, p in ipairs(selected_list) do
                  Config.save_plugin_run_as(p.ident, m.val)
                  if p.uid then Config.save_plugin_run_as(p.uid, m.val) end
                  if p.full_name then Config.save_plugin_run_as(p.full_name, m.val) end
                end

                local track = reaper.GetSelectedTrack(0, 0)
                if track then
                  for k = 0, reaper.TrackFX_GetCount(track) - 1 do
                    if FX.matches(track, k, plugin) then
                      reaper.TrackFX_SetNamedConfigParm(track, k, "run_as", tostring(m.val))
                    end
                  end
                end
              end
            end
            reaper.ImGui_EndMenu(ctx)
          end

          -- Compatibility Settings Submenu
          if reaper.ImGui_BeginMenu(ctx, "⚙️ Compatibility settings") then
            local compat = Config.get_plugin_compat(plugin.ident)
            local items = {
              { label = "Save minimal undo states", key = "compat_minimal_undo" },
              { label = "Bypass graphics hardware acceleration", key = "compat_no_accel" },
              { label = "Buggy plugin compatibility mode", key = "compat_buggy_mode" },
              { label = "Hard reset on playback start", key = "compat_hard_reset" },
              { label = "Do not process audio when silent", key = "compat_silent_bypass" },
            }
            for _, item in ipairs(items) do
              local active = compat[item.key] == true
              if reaper.ImGui_MenuItem(ctx, item.label, nil, active) then
                local new_val = not active
                for _, p in ipairs(selected_list) do
                  Config.set_plugin_compat(p.ident, item.key, new_val)
                end

                local track = reaper.GetSelectedTrack(0, 0)
                if track then
                  for k = 0, reaper.TrackFX_GetCount(track) - 1 do
                    if FX.matches(track, k, plugin) then
                      reaper.TrackFX_SetNamedConfigParm(track, k, item.key, new_val and "1" or "0")
                    end
                  end
                end
              end
            end
            reaper.ImGui_EndMenu(ctx)
          end

          reaper.ImGui_Separator(ctx)
          local os_name = reaper.GetOS()
          local reveal_label = (os_name:sub(1, 3) == "Win") and "📂 Reveal in Explorer" or "📂 Reveal in Finder"
          if reaper.ImGui_MenuItem(ctx, reveal_label) then
            reveal_plugin_in_explorer(plugin, state)
          end

          if reaper.ImGui_MenuItem(ctx, "🖼️ Assign custom thumbnail...") then
            state.assign_target_plugin = plugin
            state.custom_thumb_input = plugin.snapshot_path or ""
            state.trigger_open_assign_thumb = true
          end

          if reaper.ImGui_MenuItem(ctx, "📁 Open Snapshot Folder") then
            local dir = thumbnails_dir(state)
            ensure_dir(dir)
            open_in_explorer(dir)
          end

          reaper.ImGui_EndPopup(ctx)
        end

        reaper.ImGui_PopStyleColor(ctx, 2)

        -- Draw Card Contents (Image Thumbnail or Fallback Badge)
        local draw_list = reaper.ImGui_GetWindowDrawList(ctx)
        local card_end_x = card_start_x + card_w
        local card_end_y = card_start_y + card_h
        local img_h = card_h - 32

        -- Border
        reaper.ImGui_DrawList_AddRect(draw_list, card_start_x, card_start_y, card_end_x, card_end_y, UITheme.COLORS.CardBorder, 6.0)

        -- Thumbnail texture or Fallback
        local texture = nil
        if plugin.snapshot_path then
          texture = TextureManager.get_texture(ctx, plugin.snapshot_path)
        end

        if texture and (not reaper.APIExists("ImGui_ValidatePtr") or reaper.ImGui_ValidatePtr(texture, "ImGui_Image*")) then
          local box_w = card_w - 8
          local box_h = img_h - 4
          local render_w, render_h = box_w, box_h

          if reaper.APIExists("ImGui_Image_GetSize") then
            local ok, orig_w, orig_h = pcall(reaper.ImGui_Image_GetSize, texture)
            if ok and orig_w and orig_h and orig_w > 0 and orig_h > 0 then
              local img_aspect = orig_w / orig_h
              local box_aspect = box_w / box_h

              if img_aspect > box_aspect then
                render_w = box_w
                render_h = box_w / img_aspect
              else
                render_h = box_h
                render_w = box_h * img_aspect
              end
            end
          end

          -- Center image within box
          local draw_x = card_start_x + 4 + (box_w - render_w) * 0.5
          local draw_y = card_start_y + 4 + (box_h - render_h) * 0.5

          pcall(reaper.ImGui_DrawList_AddImage, draw_list, texture, draw_x, draw_y, draw_x + render_w, draw_y + render_h)
        else
          -- Fallback Card Header with Type Badge
          local badge_col = UITheme.get_badge_color(plugin.type)
          reaper.ImGui_DrawList_AddRectFilled(draw_list, card_start_x + 4, card_start_y + 4, card_start_x + 44, card_start_y + 22, badge_col, 4.0)
          reaper.ImGui_DrawList_AddText(draw_list, card_start_x + 8, card_start_y + 6, UITheme.COLORS.TextPrimary, plugin.type)

          -- Render Vendor name in middle
          reaper.ImGui_DrawList_AddText(draw_list, card_start_x + 8, card_start_y + (img_h / 2) - 6, UITheme.COLORS.TextMuted, plugin.vendor)
        end

        -- Render Plugin Title Footer
        local title_truncated = plugin.name
        if #title_truncated > 18 and card_w < 150 then
          title_truncated = title_truncated:sub(1, 15) .. "..."
        end
        reaper.ImGui_DrawList_AddText(draw_list, card_start_x + 6, card_start_y + img_h + 8, UITheme.COLORS.TextPrimary, title_truncated)

        if over_camera then
          reaper.ImGui_SetTooltip(ctx, state.capture and "Capture in progress" or "Capture and assign thumbnail")
        end
        draw_camera(draw_list, camera_x, camera_y, over_camera, state.capture and state.capture.plugin.ident == plugin.ident)

        -- Star indicator if favorited
        if is_fav then
          reaper.ImGui_DrawList_AddText(draw_list, card_end_x - 54, card_start_y + 6, UITheme.COLORS.StarYellow, "★")
        end

        reaper.ImGui_PopID(ctx)
      end
    end

    if state.capture_choices then
      reaper.ImGui_OpenPopup(ctx, "Choose FX instance")
      state.instances = state.capture_choices
      state.capture_choices = nil
    end
    if reaper.ImGui_BeginPopup(ctx, "Choose FX instance") then
      reaper.ImGui_Text(ctx, "Capture " .. state.capture_target.name .. " from")
      for _, choice in ipairs(state.instances) do
        if reaper.ImGui_MenuItem(ctx, choice.label) then
          capture_plugin_screenshot(state.capture_target, state, choice)
        end
      end
      reaper.ImGui_EndPopup(ctx)
    end

    -- Trigger open popups outside context item scope
    if state.trigger_open_new_cat_modal then
      state.trigger_open_new_cat_modal = nil
      reaper.ImGui_OpenPopup(ctx, "CreateNewCategoryModal")
    end

    if state.trigger_open_assign_thumb then
      state.trigger_open_assign_thumb = nil
      reaper.ImGui_OpenPopup(ctx, "AssignThumbModal")
    end

    if state.trigger_open_no_clipboard_img_popup then
      state.trigger_open_no_clipboard_img_popup = nil
      reaper.ImGui_OpenPopup(ctx, "NoClipboardImageModal")
    end

    -- Create New Category Prompt Modal
    if reaper.ImGui_BeginPopup(ctx, "CreateNewCategoryModal") then
      local selected_list = get_selected_plugin_list(state, filtered)

      reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "➕ Create New Category")
      reaper.ImGui_Separator(ctx)

      reaper.ImGui_Text(ctx, "Enter new category name:")
      reaper.ImGui_PushItemWidth(ctx, 220)
      local changed, val = reaper.ImGui_InputText(ctx, "##NewCatModalInput", state.new_category_input or "")
      if changed then state.new_category_input = val end
      reaper.ImGui_PopItemWidth(ctx)

      reaper.ImGui_Separator(ctx)
      if reaper.ImGui_Button(ctx, "Create & Assign") and state.new_category_input and state.new_category_input:match("%S") then
        local fresh_cat = state.new_category_input:match("^%s*(.-)%s*$")
        Config.add_user_category(fresh_cat)
        
        for _, p in ipairs(selected_list) do
          Config.add_category_to_plugin(p.ident, fresh_cat)
          if p.uid then Config.add_category_to_plugin(p.uid, fresh_cat) end
          if p.full_name then Config.add_category_to_plugin(p.full_name, fresh_cat) end
          
          if not p.categories then p.categories = {} end
          state.filtered = nil
          p.categories[fresh_cat] = true
          p.category = fresh_cat

          if state and state.plugins then
            for _, item in ipairs(state.plugins) do
              if item.ident == p.ident or item.uid == p.uid or item.full_name == p.full_name then
                if not item.categories then item.categories = {} end
                item.categories[fresh_cat] = true
                item.category = fresh_cat
              end
            end
          end
        end

        state.new_category_input = ""
        reaper.ImGui_CloseCurrentPopup(ctx)
      end

      reaper.ImGui_SameLine(ctx)
      if reaper.ImGui_Button(ctx, "Cancel") then
        reaper.ImGui_CloseCurrentPopup(ctx)
      end

      reaper.ImGui_EndPopup(ctx)
    end

    -- No Clipboard Image Alert Popup Modal
    if reaper.ImGui_BeginPopup(ctx, "NoClipboardImageModal") then
      reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "⚠️ No Image in Clipboard")
      reaper.ImGui_Separator(ctx)
      reaper.ImGui_Text(ctx, state.clipboard_error_message or "There is no valid image currently in your system clipboard.")
      reaper.ImGui_Text(ctx, "Copy an image or take a screenshot first, then try again.")
      reaper.ImGui_Separator(ctx)

      if reaper.ImGui_Button(ctx, "OK") then
        reaper.ImGui_CloseCurrentPopup(ctx)
      end
      reaper.ImGui_EndPopup(ctx)
    end

    if state.trigger_open_no_google_img_popup then
      state.trigger_open_no_google_img_popup = nil
      reaper.ImGui_OpenPopup(ctx, "NoGoogleImageModal")
    end

    -- No Google Image Alert Popup Modal
    if reaper.ImGui_BeginPopup(ctx, "NoGoogleImageModal") then
      reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "No Image Found on Google")
      reaper.ImGui_Separator(ctx)
      local p = state.google_search_error_plugin
      local name = p and (p.name or "this plugin") or "this plugin"
      reaper.ImGui_Text(ctx, "Could not automatically find or download a thumbnail for " .. name .. ".")
      if state.google_search_error_message and state.google_search_error_message ~= "" then
        reaper.ImGui_TextColored(ctx, UITheme.COLORS.TextMuted, state.google_search_error_message)
      end
      reaper.ImGui_Text(ctx, "Try 'Capture and assign thumbnail', 'Paste thumbnail from clipboard',")
      reaper.ImGui_Text(ctx, "or open the image search in your browser below.")
      reaper.ImGui_Separator(ctx)

      if state.google_search_query_url then
        if reaper.ImGui_Button(ctx, "🌐 Search Google Images in browser") then
          open_url(state.google_search_query_url)
        end
        reaper.ImGui_SameLine(ctx)
      end
      if reaper.ImGui_Button(ctx, "OK") then
        reaper.ImGui_CloseCurrentPopup(ctx)
      end
      reaper.ImGui_EndPopup(ctx)
    end

    if state.trigger_open_google_preview_modal then
      state.trigger_open_google_preview_modal = nil
      local mx, my = reaper.ImGui_GetMousePos(ctx)
      state.google_modal_pos_x = mx
      state.google_modal_pos_y = my
      reaper.ImGui_OpenPopup(ctx, "SelectGoogleImageModal")
    end

    -- Candidate Image Selection Modal
    if state.google_modal_pos_x and state.google_modal_pos_y then
      reaper.ImGui_SetNextWindowPos(ctx, state.google_modal_pos_x, state.google_modal_pos_y, reaper.ImGui_Cond_Appearing(), 0.5, 0.5)
    end
    if reaper.ImGui_BeginPopupModal(ctx, "SelectGoogleImageModal", true, reaper.ImGui_WindowFlags_AlwaysAutoResize()) then
      local p = state.google_search_target_plugin
      local cands = state.google_search_candidates or {}

      reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "🌐 Select Best Thumbnail")
      if p then
        reaper.ImGui_Text(ctx, "Plugin: " .. (p.name or "") .. " (" .. (p.vendor or "Unknown") .. ")")
      end
      reaper.ImGui_Text(ctx, "Double-click any candidate image below to select and assign it to this plugin:")
      reaper.ImGui_Separator(ctx)
      reaper.ImGui_Spacing(ctx)

      local cols = 2
      local item_w = 220
      local item_h = 135
      local selected_path = nil

      if reaper.ImGui_BeginTable(ctx, "CandGridTable", cols, reaper.ImGui_TableFlags_SizingFixedFit()) then
        for i, cand_path in ipairs(cands) do
          reaper.ImGui_TableNextColumn(ctx)
          reaper.ImGui_PushID(ctx, "cand_cell_" .. i)

          local texture = TextureManager.get_texture(ctx, cand_path)
          reaper.ImGui_BeginGroup(ctx)

          if texture then
            reaper.ImGui_Image(ctx, texture, item_w, item_h)
            local is_hovered = reaper.ImGui_IsItemHovered(ctx)

            if is_hovered then
              local draw_list = reaper.ImGui_GetWindowDrawList(ctx)
              local min_x, min_y = reaper.ImGui_GetItemRectMin(ctx)
              local max_x, max_y = reaper.ImGui_GetItemRectMax(ctx)
              reaper.ImGui_DrawList_AddRect(draw_list, min_x - 2, min_y - 2, max_x + 2, max_y + 2, UITheme.COLORS.AccentCyan, 4.0, nil, 2.0)

              if reaper.ImGui_IsMouseDoubleClicked(ctx, 0) then
                selected_path = cand_path
              end
            end
          else
            -- Keep the candidate usable even when its preview cannot be decoded
            reaper.ImGui_TextColored(ctx, UITheme.COLORS.TextMuted, string.format("Preview unavailable (%d)", i))
          end

          if reaper.ImGui_Button(ctx, string.format("Use candidate #%d", i), item_w, 0) then
            selected_path = cand_path
          end

          reaper.ImGui_EndGroup(ctx)

          reaper.ImGui_PopID(ctx)
        end
        reaper.ImGui_EndTable(ctx)
      end

      if selected_path and p then
        local dest_path, temp_path = thumbnail_paths(p, state)

        local infile = io.open(selected_path, "rb")
        if infile then
          local data = infile:read("*a")
          infile:close()
          local outfile = io.open(temp_path, "wb")
          if outfile then
            local written = data and outfile:write(data)
            if not outfile:close() or not written then os.remove(temp_path) end
          end
        end

        local final_path = commit_capture(temp_path, dest_path)
        if final_path then
          assign_snapshot(p, state, final_path)
          set_status(state, "✅ Thumbnail assigned to " .. (p.name or "plugin"), 5)
        else
          os.remove(temp_path)
          set_status(state, "Could not save thumbnail", 7)
        end

        reaper.ImGui_CloseCurrentPopup(ctx)
      end

      reaper.ImGui_Separator(ctx)
      reaper.ImGui_Spacing(ctx)

      if reaper.ImGui_Button(ctx, "Cancel", 120, 0) then
        reaper.ImGui_CloseCurrentPopup(ctx)
      end

      reaper.ImGui_EndPopup(ctx)
    end

    -- Custom Thumbnail Assignment Popup Modal
    if reaper.ImGui_BeginPopup(ctx, "AssignThumbModal") then
      local p = state.assign_target_plugin
      if p then
        reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, "Assign Custom Thumbnail")
        reaper.ImGui_Text(ctx, "Plugin: " .. p.name .. " (" .. p.type .. ")")
        reaper.ImGui_Separator(ctx)

        reaper.ImGui_Text(ctx, "Image file path (.png / .jpg):")
        reaper.ImGui_PushItemWidth(ctx, 360)
        local changed, new_path = reaper.ImGui_InputText(ctx, "##ThumbPathInput", state.custom_thumb_input or "")
        if changed then state.custom_thumb_input = new_path end
        reaper.ImGui_PopItemWidth(ctx)

        if reaper.ImGui_Button(ctx, "Save Thumbnail") then
          assign_snapshot(p, state, state.custom_thumb_input ~= "" and state.custom_thumb_input or nil)
          reaper.ImGui_CloseCurrentPopup(ctx)
        end

        reaper.ImGui_SameLine(ctx)
        if reaper.ImGui_Button(ctx, "Clear / Reset") then
          assign_snapshot(p, state, nil)
          reaper.ImGui_CloseCurrentPopup(ctx)
        end
      end
      reaper.ImGui_EndPopup(ctx)
    end

    -- Check if user dropped dragged plugin(s) onto a REAPER track or arrange view
    if (state.dragging_plugin or state.dragging_plugins) and (reaper.ImGui_IsMouseReleased(ctx, 0) or not reaper.ImGui_IsMouseDown(ctx, 0)) then
      local mx, my = reaper.GetMousePosition()
      local allowed, track = FX.drop_target(mx, my)
      if allowed and not state.drag_cancelled then
        local err = FX.insert(state.dragging_plugins or {state.dragging_plugin}, track)
        if err then set_status(state, err, 8) end
      end
      state.drag_cancelled = nil
      state.dragging_plugin = nil
      state.dragging_plugins = nil
    end

    reaper.ImGui_EndChild(ctx)
  end
end

function UIViews.draw_statusbar(ctx, state)
  local fav_count = 0
  for _, is_fav in pairs(state.favorites) do
    if is_fav then fav_count = fav_count + 1 end
  end

  local sel_count = 0
  if state.selected_plugins then
    for _ in pairs(state.selected_plugins) do
      sel_count = sel_count + 1
    end
  end

  local status_text = string.format("Total Plugins: %d  |  Favorites: %d  |  Selected: %d",
    #state.plugins, fav_count, sel_count)

  if state.status_message and reaper.time_precise() <= (state.status_message_until or math.huge) then
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.AccentCyan, state.status_message)
    if reaper.ImGui_IsItemHovered(ctx) then reaper.ImGui_SetTooltip(ctx, state.status_message) end
  else
    reaper.ImGui_TextColored(ctx, UITheme.COLORS.TextMuted, status_text)
  end
end

return UIViews
