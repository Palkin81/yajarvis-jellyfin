-- Jellyfin radio provider for YaJarvis 0.11.0+
local cfg = { url = "", api_key = "" }
local state = {
  phase = "idle", queue = {}, track = nil, pos = 0, started_at = 0,
  timer = nil, error = "", generation = 0
}

local function trim(v)
  return tostring(v or ""):match("^%s*(.-)%s*$")
end

local function base_url()
  return trim(cfg.url):gsub("/+$", "")
end

local function encode(v)
  return tostring(v or ""):gsub("([^%w%-_%.~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end)
end

local function api_url(path)
  return base_url() .. path
end

local function request(path)
  if base_url() == "" then error("Укажите адрес Jellyfin в настройках плагина") end
  if trim(cfg.api_key) == "" then error("Укажите API-ключ Jellyfin в настройках плагина") end
  local sep = path:find("?", 1, true) and "&" or "?"
  local response = jarvis.fetch(api_url(path .. sep .. "api_key=" .. encode(cfg.api_key)), {
    method = "GET",
    headers = { ["Accept"] = "application/json" },
    timeout_ms = 10000
  })
  if not response or not response.ok then
    local status = response and response.status or "нет ответа"
    error("Jellyfin вернул HTTP " .. tostring(status))
  end
  local ok, data = pcall(jarvis.json.decode, response.body or "")
  if not ok or type(data) ~= "table" then error("Jellyfin вернул некорректный JSON") end
  return data
end

local function duration_of(item)
  local ticks = tonumber(item.RunTimeTicks) or 0
  return math.max(0, math.floor(ticks / 10000000))
end

local function parse_items(data)
  local out = {}
  if type(data.Items) ~= "table" then return out end
  for _, item in ipairs(data.Items) do
    if type(item) == "table" and trim(item.Id) ~= "" then
      local artists = type(item.Artists) == "table" and item.Artists or {}
      local artist = type(artists[1]) == "table" and artists[1].Name or item.AlbumArtist
      out[#out + 1] = {
        ID = tostring(item.Id),
        Title = trim(item.Name) ~= "" and trim(item.Name) or "Без названия",
        Author = trim(artist),
        Album = trim(item.Album),
        Duration = duration_of(item)
      }
    end
  end
  return out
end

local function fetch_random()
  local data = request("/Items?IncludeItemTypes=Audio&Recursive=true&SortBy=Random&Limit=50&Fields=RunTimeTicks,Genres,Album,Artists,AlbumArtist")
  local items = parse_items(data)
  if #items == 0 then error("В медиатеке Jellyfin не найдены аудиотреки") end
  return items
end

local function cancel_timer()
  if state.timer then
    pcall(jarvis.timers.cancel, state.timer)
    state.timer = nil
  end
end

local function stream_url(track)
  return api_url("/Audio/" .. encode(track.ID) .. "/universal?UserId=&Container=mp3&api_key=" .. encode(cfg.api_key))
end

local function arm_next(duration, generation)
  cancel_timer()
  if duration > 0 then
    state.timer = jarvis.timers.after(math.max(1000, duration * 1000 + 500), function()
      if state.generation == generation and state.phase == "playing" then
        local ok, err = pcall(function() next_track(true) end)
        if not ok then
          state.error = tostring(err)
          state.phase = "idle"
          jarvis.log("Jellyfin: " .. state.error)
        end
      end
    end)
  end
end

local function play_track(track, offset)
  cancel_timer()
  state.generation = state.generation + 1
  state.track = track
  state.pos = math.max(0, tonumber(offset) or 0)
  state.started_at = jarvis.now()
  state.phase = "playing"
  state.error = ""
  local ok, result = pcall(jarvis.audio.play, stream_url(track), {
    start_sec = state.pos,
    duration = math.max(0, (track.Duration or 0) - state.pos)
  })
  if not ok then
    state.phase = "idle"
    state.error = tostring(result)
    error(result)
  end
  arm_next(math.max(0, (track.Duration or 0) - state.pos), state.generation)
  return track
end

function next_track(autofill)
  if #state.queue == 0 and autofill then
    local fresh = fetch_random()
    for _, item in ipairs(fresh) do
      if not state.track or item.ID ~= state.track.ID then
        state.queue[#state.queue + 1] = item
        if #state.queue >= 50 then break end
      end
    end
  end
  local track = table.remove(state.queue, 1)
  if not track then
    state.phase = "idle"
    state.track = nil
    cancel_timer()
    return nil
  end
  return play_track(track, 0)
end

local function fill_queue()
  if #state.queue >= 25 then return end
  local fresh = fetch_random()
  local seen = {}
  for _, t in ipairs(state.queue) do seen[t.ID] = true end
  if state.track then seen[state.track.ID] = true end
  for _, t in ipairs(fresh) do
    if not seen[t.ID] and #state.queue < 50 then
      seen[t.ID] = true
      state.queue[#state.queue + 1] = t
    end
  end
end

local function current_position()
  if state.phase == "playing" then
    return state.pos + math.max(0, math.floor((jarvis.now() - state.started_at) / 1000))
  end
  return state.pos
end

local function snapshot()
  local active = state.track ~= nil and state.phase ~= "idle"
  return {
    playing = state.phase == "playing",
    active = active,
    paused = state.phase == "paused",
    cur = active and state.track or { ID = "", Title = "", Author = "", Album = "", Duration = 0 },
    pos = active and current_position() or 0,
    status = state.error ~= "" and state.error or (state.phase == "paused" and "На паузе" or (active and ("Играет «" .. state.track.Title .. "»") or "Сейчас ничего не играет"))
  }
end

local function reply(value)
  return { state = snapshot(), value = value }
end

function init()
  state.phase = "idle"
end

function configure(settings)
  settings = type(settings) == "table" and settings or {}
  if trim(settings.url) ~= "" then cfg.url = trim(settings.url) end
  if trim(settings.api_key) ~= "" then cfg.api_key = trim(settings.api_key) end
end

function panel_action(req)
  req = type(req) == "table" and req or {}
  if trim(req.action) ~= "check" then error("Неизвестное действие") end
  local data = request("/System/Info/Public")
  local name = trim(data.ServerName)
  return { message = name ~= "" and ("Связь с Jellyfin установлена: " .. name) or "Связь с Jellyfin установлена." }
end

function music(req)
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}
  if op == "state" then return reply(snapshot()) end
  if op == "play" then
    if #state.queue == 0 then fill_queue() end
    local t = next_track(false)
    return reply(t)
  elseif op == "pause" then
    if state.phase == "playing" then
      state.pos = current_position()
      cancel_timer()
      jarvis.audio.stop()
      state.phase = "paused"
    end
    return reply(snapshot())
  elseif op == "resume" then
    if state.phase == "paused" and state.track then play_track(state.track, state.pos) end
    return reply(snapshot())
  elseif op == "stop" then
    cancel_timer()
    jarvis.audio.stop()
    state.phase, state.track, state.queue = "idle", nil, {}
    state.pos = 0
    return reply(snapshot())
  elseif op == "next" then
    return reply(next_track(true))
  elseif op == "volume" then
    local value = tonumber(args.v or args.volume)
    if value and jarvis.audio and jarvis.audio.set_gain then jarvis.audio.set_gain(value) end
    return reply(value)
  end
  error("Операция не поддерживается: " .. op)
end

function volume(req)
  req = type(req) == "table" and req or {}
  local value = tonumber(req.v)
  if value and jarvis.audio and jarvis.audio.set_gain then jarvis.audio.set_gain(value) end
  return true
end

function command(text)
  local phrase = jarvis.norm(tostring(text or ""))
  if phrase == "включи джеллифин" or phrase == "включи радио из медиатеки" then
    local ok, err = pcall(function()
      fill_queue()
      next_track(false)
    end)
    if not ok then
      state.error = tostring(err)
      state.phase = "idle"
      return "Не удалось запустить радио Jellyfin: " .. state.error
    end
    return "Включаю радио из медиатеки Jellyfin."
  end
  return nil
end

function stop()
  cancel_timer()
  if jarvis.audio then jarvis.audio.stop() end
  state.phase = "idle"
  state.track = nil
  state.queue = {}
end

return {
  init = init,
  configure = configure,
  stop = stop,
  music = music,
  volume = volume,
  command = command,
  panel_action = panel_action
}
