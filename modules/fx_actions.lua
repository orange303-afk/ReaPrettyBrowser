local Config = require("modules.config")
local FX = {}

local function add_fx(track, plugin)
  local instrument = plugin.is_instrument or plugin.category == "Instruments"
    or (plugin.full_name and plugin.full_name:find("!!!VSTi", 1, true))
  local slot = instrument and -1000 or -1
  local tried = {}
  for _, key in ipairs({"reaper_ident", "reaper_name", "ident", "full_name", "raw_key", "name"}) do
    local candidate = plugin[key]
    if candidate and candidate ~= "" and not tried[candidate] then
      tried[candidate] = true
      local index = reaper.TrackFX_AddByName(track, candidate, false, slot)
      if index >= 0 then return index end
    end
  end
  return -1
end

local function is_default_or_unnamed_track_name(name)
  if not name or name:match("^%s*$") then
    return true
  end
  local lower = name:lower():match("^%s*(.-)%s*$")
  if lower == "track" or lower:match("^track[ %-_#]*%d*[%:%.]*$")
     or lower == "трек" or lower:match("^трек[ %-_#]*%d*[%:%.]*$") then
    return true
  end
  return false
end

-- Helper to insert FX on a specific REAPER track
local function insert_plugin_to_track(track, plugin)
  if not track or not plugin then return false end

  local fx_count_before = reaper.TrackFX_GetCount(track)
  local _, current_name = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
  local is_unnamed = is_default_or_unnamed_track_name(current_name)

  local fx_index = add_fx(track, plugin)
  if fx_index >= 0 then
    -- Rename track if it was empty (0 FX before insertion) and unnamed/default-named
    if fx_count_before == 0 and is_unnamed and plugin.name and plugin.name ~= "" then
      reaper.GetSetMediaTrackInfo_String(track, "P_NAME", plugin.name, true)
      reaper.TrackList_AdjustWindows(false)
      reaper.UpdateArrange()
    end

    local run_as = Config.get_plugin_run_as(plugin.ident)
    if run_as and run_as > 0 then
      reaper.TrackFX_SetNamedConfigParm(track, fx_index, "run_as", tostring(run_as))
    end

    local compat = Config.get_plugin_compat(plugin.ident)
    if compat then
      for key, active in pairs(compat) do
        if active then
          reaper.TrackFX_SetNamedConfigParm(track, fx_index, key, "1")
        end
      end
    end

    reaper.TrackFX_Show(track, fx_index, 3)
    return true
  end

  return false
end

-- Create a new REAPER track configured with MIDI: ALL Input, Record: input, Stereo Output & Input Quantize (1/16, note-offs)
local function create_configured_track(name)
  local track_idx = reaper.CountTracks(0)
  reaper.InsertTrackAtIndex(track_idx, true)
  local track = reaper.GetTrack(0, track_idx)

  if track then
    if name and name ~= "" then
      reaper.GetSetMediaTrackInfo_String(track, "P_NAME", name, true)
    end
    reaper.SetOnlyTrackSelected(track)
    reaper.SetMediaTrackInfo_Value(track, "I_RECINPUT", 6112)
    reaper.SetMediaTrackInfo_Value(track, "I_RECMODE", 0) -- Record: input (audio or MIDI)
    reaper.SetMediaTrackInfo_Value(track, "I_RECARM", 1)
    reaper.SetMediaTrackInfo_Value(track, "I_RECMON", 1)
    reaper.SetMediaTrackInfo_Value(track, "I_NCHAN", 2)
    reaper.SetMediaTrackInfo_Value(track, "B_MAINSEND", 1)

    -- Configure Input Quantize: Enabled (1), Nearest (0), Note-offs enabled (1), 1/16 grid (0.25), Strength 100%
    local ret, chunk = reaper.GetTrackStateChunk(track, "", false)
    if ret and chunk then
      local inq_str = "INQ 1 0 1 0.25 100 0 0 100"
      if chunk:find("INQ ") then
        chunk = chunk:gsub("INQ [^\n\r]+", inq_str)
      else
        chunk = chunk:gsub("(\nREC [^\n\r]+)", "%1\n" .. inq_str)
      end
      reaper.SetTrackStateChunk(track, chunk, false)
    end

    reaper.TrackList_AdjustWindows(false)
    reaper.UpdateArrange()
  end

  return track
end


function FX.insert(list, target)
  if #list == 0 then return end
  local failed = {}
  reaper.Undo_BeginBlock()
  local ok, err = pcall(function()
    local track = target or create_configured_track(list[1].name)
    for _, plugin in ipairs(list) do
      if not insert_plugin_to_track(track, plugin) then
        failed[#failed + 1] = plugin.name
      end
    end
    if not target and track and #failed == #list then reaper.DeleteTrack(track) end
  end)
  reaper.Undo_EndBlock("ReaPrettyBrowser: Add " .. (#list == 1 and list[1].name or #list .. " plugins"), -1)
  if not ok then return tostring(err) end
  if #failed > 0 then return "Could not load: " .. table.concat(failed, ", ") end
end

function FX.drop_target(x, y)
  local track = reaper.GetTrackFromPoint(x, y)
  if track then return true, track end
  if reaper.JS_Window_FromPoint and reaper.JS_Window_FindChildByID then
    local arrange = reaper.JS_Window_FindChildByID(reaper.GetMainHwnd(), 1000)
    return arrange ~= nil and reaper.JS_Window_FromPoint(x, y) == arrange
  end
  if reaper.BR_GetMouseCursorContext then
    return reaper.BR_GetMouseCursorContext() == "arrange"
  end
  if reaper.GetThingFromPoint then
    local _, area = reaper.GetThingFromPoint(x, y)
    return area == "arrange"
  end
  return false
end

function FX.matches(track, index, plugin)
  if reaper.TrackFX_GetNamedConfigParm then
    local ok, ident = reaper.TrackFX_GetNamedConfigParm(track, index, "fx_ident")
    if ok and plugin.reaper_ident and plugin.reaper_ident ~= "" then
      if ident == plugin.reaper_ident then return true end
      -- VST2 instances can append a numeric unique ID to the installed path.
      if ident:gsub("<%-?%d+$", "") == plugin.reaper_ident and plugin.type == "VST" then
        local _, original = reaper.TrackFX_GetNamedConfigParm(track, index, "fx_name")
        if original == plugin.reaper_name then return true end
      end
    end
  end
  local _, name = reaper.TrackFX_GetFXName(track, index, "")
  return (name and name == plugin.reaper_name) or name == plugin.ident
    or name == plugin.type .. "i: " .. plugin.full_name
end

local function find_instances(plugin, project)
  local best, choices = 0, {}
  for i = -1, reaper.CountTracks(project) - 1 do
    local track = i == -1 and reaper.GetMasterTrack(project) or reaper.GetTrack(project, i)
    for index = 0, reaper.TrackFX_GetCount(track) - 1 do
      if FX.matches(track, index, plugin) then
        local floating = reaper.TrackFX_GetFloatingWindow(track, index)
        local score = (floating and 2 or 0) + (reaper.IsTrackSelected(track) and 1 or 0)
        if score > best then best, choices = score, {} end
        if score == best then
          local _, name = reaper.GetTrackName(track)
          choices[#choices + 1] = {
            track = track, index = index, project = project,
            guid = reaper.TrackFX_GetFXGUID(track, index),
            label = string.format("%d. %s (FX %d)", i + 1, name, index + 1)
          }
        end
      end
    end
  end
  return choices
end

local function valid_track(job)
  return job.track and reaper.ValidatePtr(job.project, "ReaProject*")
    and reaper.ValidatePtr2(job.project, job.track, "MediaTrack*")
    and reaper.GetTrackGUID(job.track) == job.track_guid
end

function FX.capture_window(job)
  if job.project ~= reaper.EnumProjects(-1) or not valid_track(job) then return nil, "Capture cancelled" end
  if reaper.TrackFX_GetFXGUID(job.track, job.index) ~= job.guid then return nil, "FX changed during capture" end
  return reaper.TrackFX_GetFloatingWindow(job.track, job.index)
end

function FX.finish_capture(job)
  if not valid_track(job) then return end
  local track = job.track
  local index
  for i = 0, reaper.TrackFX_GetCount(track) - 1 do
    if reaper.TrackFX_GetFXGUID(track, i) == job.guid then index = i break end
  end
  if job.temporary then
    -- Other edits may have occurred since the capture began. Remove only our
    -- own FX or empty preview track, never undo the surrounding project.
    reaper.Undo_BeginBlock2(job.project)
    if reaper.TrackFX_GetCount(track) == (index and 1 or 0) and reaper.CountTrackMediaItems(track) == 0 then
      reaper.DeleteTrack(track)
    else
      if index then reaper.TrackFX_Delete(track, index) end
      reaper.SetMediaTrackInfo_Value(track, "B_SHOWINTCP", 1)
      reaper.SetMediaTrackInfo_Value(track, "B_SHOWINMIXER", 1)
    end
    reaper.Undo_EndBlock2(job.project, "ReaPrettyBrowser: Remove preview", -1)
  elseif job.opened and index then
    reaper.TrackFX_Show(track, index, 2)
  end
end

function FX.prepare_capture(plugin, choice)
  local project = reaper.EnumProjects(-1)
  if not choice then
    local choices = find_instances(plugin, project)
    if #choices > 1 then return nil, choices end
    choice = choices[1]
  end
  local job = choice or {project = project, temporary = true}
  job.plugin = plugin
  if job.temporary then
    reaper.Undo_BeginBlock2(project)
  end
  local ok = pcall(function()
    if job.temporary then
      local pos = reaper.CountTracks(project)
      reaper.InsertTrackAtIndex(pos, false)
      local track = assert(reaper.GetTrack(project, pos))
      job.track, job.track_guid = track, reaper.GetTrackGUID(track)
      reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "ReaPrettyBrowser preview", true)
      reaper.SetMediaTrackInfo_Value(track, "B_MAINSEND", 0)
      reaper.SetMediaTrackInfo_Value(track, "B_SHOWINTCP", 0)
      reaper.SetMediaTrackInfo_Value(track, "B_SHOWINMIXER", 0)
      job.index = add_fx(track, plugin)
      assert(job.index >= 0)
      job.guid = reaper.TrackFX_GetFXGUID(track, job.index)
      assert(FX.matches(track, job.index, plugin))
    else
      assert(project == job.project and reaper.ValidatePtr2(project, job.track, "MediaTrack*"))
      job.track_guid = reaper.GetTrackGUID(job.track)
      assert(reaper.TrackFX_GetFXGUID(job.track, job.index) == job.guid)
    end
    job.opened = not reaper.TrackFX_GetFloatingWindow(job.track, job.index)
    reaper.TrackFX_Show(job.track, job.index, 3)
  end)
  if job.temporary then
    reaper.Undo_EndBlock2(project, "ReaPrettyBrowser: Preview " .. plugin.name, -1)
  end
  if ok then return job end
  FX.finish_capture(job)
end

return FX
