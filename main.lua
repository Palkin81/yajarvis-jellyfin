-- Jellyfin radio provider for YaJarvis 0.11.0+
local cfg = { url = "", api_key = "", user_id = "", auth_mode = "api_key", username = "", password = "", token = "", auth_user_id = "" }
local quick_connect = { secret = "", code = "", started_at = 0, timer = nil }
local state = {
  phase = "idle",
  queue = {},
  prev_stack = {},
  shuffle = false,
  radio = true,
  repeat_mode = "off",
  track = nil,
  pos = 0,
  dur = 0,
  offset = 0,
  audio_generation = nil,
  transitioned = false,
  poll_timer = nil,
  consecutive_errors = 0,
  error = "",
}

local function trim(value)
  return tostring(value or ""):match("^%s*(.-)%s*$")
end

local function encode(value)
  return tostring(value or ""):gsub("([^%w%-_%.~])", function(char)
    return string.format("%%%02X", string.byte(char))
  end)
end

local function base_url()
  return trim(cfg.url):gsub("/+$", "")
end

local function redact_secret(value)
  local message = tostring(value or "")
  local secrets = { cfg.api_key, cfg.password, cfg.token, quick_connect.secret }
  for _, secret in ipairs(secrets) do
    if type(secret) == "string" and secret ~= "" then
      local escaped = secret:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
      message = message:gsub(escaped, "***")
      local encoded = encode(secret)
      if encoded ~= secret then
        local encoded_pattern = encoded:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
        message = message:gsub(encoded_pattern, "***")
      end
    end
  end
  message = message:gsub("([Aa][Pp][Ii][Kk][Ee][Yy]=)[^&%s]+", "%1***")
  message = message:gsub("([Ss][Ee][Cc][Rr][Ee][Tt]=)[^&%s]+", "%1***")
  return message
end

local function log_safe(message)
  jarvis.log(redact_secret(message))
end

local function empty_array()
  return jarvis.json.decode("[]")
end

local function array_or_empty(value)
  if type(value) ~= "table" or #value == 0 then
    return empty_array()
  end
  return value
end

local function apply_settings(invalidate)
  local settings = type(jarvis.settings) == "table" and jarvis.settings or {}
  local next_url = trim(settings.url):gsub("/+$", "")
  local next_api_key = trim(settings.api_key)
  local next_user_id = trim(settings.user_id)
  local next_mode = trim(settings.auth_mode) ~= "" and trim(settings.auth_mode) or "api_key"
  local next_username = trim(settings.username)
  local next_password = trim(settings.password)

  local changed = cfg.url ~= next_url or cfg.auth_mode ~= next_mode
    or cfg.username ~= next_username or cfg.password ~= next_password
    or cfg.api_key ~= next_api_key
  cfg.url = next_url
  cfg.api_key = next_api_key
  cfg.user_id = next_user_id
  cfg.auth_mode = next_mode
  cfg.username = next_username
  cfg.password = next_password

  if invalidate and changed then
    cfg.token = ""
    cfg.auth_user_id = ""
    pcall(jarvis.store.set, "jellyfin_auth", nil)
  end
end

local function client_auth_header()
  return 'MediaBrowser Client="YaJarvis", Device="YaJarvis", DeviceId="yajarvis-jellyfin", Version="0.3.0"'
end

local function active_token()
  if cfg.auth_mode == "api_key" then return cfg.api_key end
  return cfg.token
end

local function auth_header()
  if base_url() == "" then error("Укажите адрес Jellyfin в настройках плагина") end
  local token = active_token()
  if token == "" then
    if cfg.auth_mode == "password" then
      error("Не удалось получить токен Jellyfin. Проверьте логин и пароль.")
    elseif cfg.auth_mode == "quick_connect" then
      error("Сначала нажмите «Подключить через Quick Connect» и подтвердите код в клиенте Jellyfin.")
    end
    error("Укажите API-ключ Jellyfin в настройках плагина")
  end
  return 'MediaBrowser Token="' .. token .. '"'
end

local function raw_request(path, method, body, authorization)
  if base_url() == "" then error("Укажите адрес Jellyfin в настройках плагина") end
  local headers = { ["Accept"] = "application/json" }
  if authorization and authorization ~= "" then headers["Authorization"] = authorization end
  if body ~= nil then headers["Content-Type"] = "application/json" end
  local options = {
    method = method or "GET",
    headers = headers,
    timeout_ms = 10000,
  }
  if body ~= nil then options.body = body end
  local ok, response = pcall(jarvis.fetch, base_url() .. path, options)
  if not ok then error("Ошибка запроса Jellyfin: " .. redact_secret(response)) end
  if type(response) ~= "table" then error("Jellyfin не вернул HTTP-ответ") end
  return response
end

local function decode_response(response)
  if not response.ok then
    error("Jellyfin вернул HTTP " .. tostring(response.status or "нет ответа"))
  end
  local decoded, data = pcall(jarvis.json.decode, response.body or "")
  if not decoded then error("Jellyfin вернул некорректный JSON") end
  return data
end

local function save_auth(data)
  local token = type(data) == "table" and trim(data.AccessToken) or ""
  if token == "" then error("Jellyfin не вернул токен доступа") end
  local user = type(data.User) == "table" and data.User or {}
  cfg.token = token
  cfg.auth_user_id = trim(user.Id)
  local saved = {
    url = base_url(),
    mode = cfg.auth_mode,
    username = cfg.username,
    token = token,
    user_id = cfg.auth_user_id,
  }
  local ok, err = pcall(jarvis.store.set, "jellyfin_auth", saved)
  if not ok then
    cfg.token = ""
    cfg.auth_user_id = ""
    error("Не удалось сохранить токен Jellyfin: " .. redact_secret(err))
  end
  return user
end

local function load_saved_auth()
  local ok, saved = pcall(jarvis.store.get, "jellyfin_auth")
  if ok and type(saved) == "table"
    and saved.url == base_url()
    and saved.mode == cfg.auth_mode
    and saved.username == cfg.username
    and trim(saved.token) ~= "" then
    cfg.token = trim(saved.token)
    cfg.auth_user_id = trim(saved.user_id)
  end
end

local function authenticate_password()
  if cfg.username == "" then error("Укажите логин Jellyfin в настройках плагина") end
  if cfg.password == "" then error("Укажите пароль Jellyfin в настройках плагина") end
  local body = jarvis.json.encode({ Username = cfg.username, Pw = cfg.password })
  local response = raw_request("/Users/AuthenticateByName", "POST", body, client_auth_header())
  local data = decode_response(response)
  if type(data) ~= "table" then error("Jellyfin вернул некорректный результат авторизации") end
  save_auth(data)
  return data
end

local function ensure_authenticated()
  if cfg.auth_mode == "api_key" then
    if cfg.api_key == "" then error("Укажите API-ключ Jellyfin в настройках плагина") end
    return
  end
  if cfg.auth_mode ~= "password" and cfg.auth_mode ~= "quick_connect" then
    error("Неизвестный способ авторизации Jellyfin")
  end
  if cfg.token ~= "" then return end
  if cfg.auth_mode == "password" then
    authenticate_password()
    return
  end
  error("Сначала подключитесь через Quick Connect и подтвердите код в Jellyfin.")
end

local function request(path)
  ensure_authenticated()
  local response = raw_request(path, "GET", nil, auth_header())
  local data = decode_response(response)
  if type(data) ~= "table" then error("Jellyfin вернул некорректный JSON") end
  return data
end

local function cancel_quick_connect_timer()
  if quick_connect.timer then
    pcall(jarvis.timers.cancel, quick_connect.timer)
    quick_connect.timer = nil
  end
end

local function poll_quick_connect()
  if quick_connect.secret == "" then
    cancel_quick_connect_timer()
    return false
  end
  if jarvis.now() - quick_connect.started_at > 600000 then
    quick_connect.secret = ""
    quick_connect.code = ""
    cancel_quick_connect_timer()
    jarvis.status("Jellyfin Quick Connect: срок действия кода истёк")
    return false
  end

  local response = raw_request("/QuickConnect/Connect?Secret=" .. encode(quick_connect.secret), "GET", nil, nil)
  local data = decode_response(response)
  if type(data) ~= "table" then error("Некорректный ответ Quick Connect") end
  if data.Authenticated ~= true then return false end

  local secret = trim(data.Secret) ~= "" and trim(data.Secret) or quick_connect.secret
  local body = jarvis.json.encode({ Secret = secret })
  local auth_response = raw_request(
    "/Users/AuthenticateWithQuickConnect", "POST", body, client_auth_header()
  )
  if not auth_response.ok and (auth_response.status == 400 or auth_response.status == 401) then
    -- Jellyfin 10.7 used Token; 10.8+ uses Secret.
    local legacy_body = jarvis.json.encode({ Token = secret })
    auth_response = raw_request(
      "/Users/AuthenticateWithQuickConnect", "POST", legacy_body, client_auth_header()
    )
  end
  local auth_data = decode_response(auth_response)
  local user = save_auth(auth_data)
  quick_connect.secret = ""
  quick_connect.code = ""
  cancel_quick_connect_timer()
  local name = trim(user.Name)
  jarvis.status(name ~= "" and ("Jellyfin подключён: " .. name) or "Jellyfin подключён")
  return true
end

local function begin_quick_connect()
  if cfg.auth_mode ~= "quick_connect" then
    error("Выберите «Quick Connect» в способе авторизации")
  end
  local enabled_response = raw_request("/QuickConnect/Enabled", "GET", nil, nil)
  local enabled = decode_response(enabled_response)
  if enabled ~= true then
    error("Quick Connect выключен на сервере Jellyfin. Включите его в панели управления сервера.")
  end

  local response = raw_request("/QuickConnect/Initiate", "POST", "{}", client_auth_header())
  if not response.ok and (response.status == 404 or response.status == 405) then
    response = raw_request("/QuickConnect/Initiate", "GET", nil, client_auth_header())
  end
  local data = decode_response(response)
  if type(data) ~= "table" or trim(data.Secret) == "" or trim(data.Code) == "" then
    error("Jellyfin не вернул код Quick Connect")
  end

  cancel_quick_connect_timer()
  quick_connect.secret = trim(data.Secret)
  quick_connect.code = trim(data.Code)
  quick_connect.started_at = jarvis.now()
  quick_connect.timer = jarvis.timers.every(5000, function()
    local ok, result = pcall(poll_quick_connect)
    if not ok then
      log_safe("Ошибка проверки Jellyfin Quick Connect: " .. tostring(result))
      jarvis.status("Jellyfin Quick Connect: ошибка проверки, повторяю")
    elseif result == false and quick_connect.secret ~= "" then
      jarvis.status("Jellyfin Quick Connect: ожидает подтверждения, код " .. quick_connect.code)
    end
  end)
  jarvis.status("Jellyfin Quick Connect: ожидает подтверждения, код " .. quick_connect.code)
  return {
    message = "Код Quick Connect: " .. quick_connect.code
      .. ". Откройте Jellyfin на телефоне или компьютере, перейдите в Настройки → Quick Connect и подтвердите этот код. Плагин проверяет подтверждение автоматически."
  }
end
local function duration_of(item)
  return math.max(0, math.floor((tonumber(item.RunTimeTicks) or 0) / 10000000))
end

local function parse_items(data)
  local result = {}
  if type(data.Items) ~= "table" then return result end
  for _, item in ipairs(data.Items) do
    if type(item) == "table" and trim(item.Id) ~= "" then
      local artists = type(item.Artists) == "table" and item.Artists or {}
      local artist = type(artists[1]) == "string" and artists[1] or item.AlbumArtist
      result[#result + 1] = {
        ID = tostring(item.Id),
        Title = trim(item.Name) ~= "" and trim(item.Name) or "Без названия",
        Author = trim(artist),
        Album = trim(item.Album),
        Art = "",
        Url = "",
        Duration = duration_of(item),
      }
    end
  end
  return result
end


local function list_users()
  local users = request("/Users")
  if type(users) ~= "table" then error("Jellyfin не вернул список пользователей") end
  return users
end

local function resolve_user_id()
  if cfg.auth_user_id ~= "" then return cfg.auth_user_id end
  if cfg.user_id ~= "" then return cfg.user_id end
  local users = list_users()
  if #users == 1 and trim(users[1].Id) ~= "" then return tostring(users[1].Id) end
  error("Для медиатеки укажите User ID Jellyfin в настройках. Нажмите «Показать пользователей», чтобы узнать ID.")
end

local function user_items_path(user_id, query)
  return "/Users/" .. encode(user_id) .. "/Items?" .. query
end

local function parse_collection_items(data, kind)
  local result = {}
  if type(data.Items) ~= "table" then return result end
  for _, item in ipairs(data.Items) do
    if type(item) == "table" and trim(item.Id) ~= "" then
      local artists = type(item.Artists) == "table" and item.Artists or {}
      local author = type(artists[1]) == "string" and artists[1] or item.AlbumArtist
      local id = tostring(item.Id)
      if kind == "album" then id = "album:" .. id end
      if kind == "artist" then id = "artist:" .. id end
      result[#result + 1] = {
        ID = id,
        Title = trim(item.Name) ~= "" and trim(item.Name) or "Без названия",
        Author = kind == "album" and trim(author) or "",
        Thumb = "",
        Count = tostring(math.max(0, tonumber(item.ChildCount) or 0)),
        Generated = false,
      }
    end
  end
  return result
end

local function collection_tracks(id)
  id = trim(id)
  if id == "" then error("Не указан id коллекции") end
  local user_id = resolve_user_id()
  local data
  local title
  if id == "liked" then
    data = request(user_items_path(user_id,
      "Filters=IsFavorite&IncludeItemTypes=Audio&Recursive=true&Limit=200"
      .. "&Fields=RunTimeTicks,Album,Artists,AlbumArtist"))
    title = "Мне нравится"
  elseif id:sub(1, 6) == "album:" then
    local item_id = id:sub(7)
    if item_id == "" then error("Не указан id альбома") end
    data = request(user_items_path(user_id,
      "ParentId=" .. encode(item_id) .. "&IncludeItemTypes=Audio&Recursive=true&Limit=200"
      .. "&Fields=RunTimeTicks,Album,Artists,AlbumArtist"))
    title = "Альбом"
  elseif id:sub(1, 7) == "artist:" then
    local item_id = id:sub(8)
    if item_id == "" then error("Не указан id исполнителя") end
    data = request(user_items_path(user_id,
      "ArtistIds=" .. encode(item_id) .. "&IncludeItemTypes=Audio&Recursive=true&Limit=200"
      .. "&Fields=RunTimeTicks,Album,Artists,AlbumArtist"))
    title = "Исполнитель"
  else
    data = request("/Playlists/" .. encode(id) .. "/Items?UserId=" .. encode(user_id)
      .. "&Limit=200&Fields=RunTimeTicks,Album,Artists,AlbumArtist")
    title = "Плейлист Jellyfin"
  end
  return parse_items(data), title
end

local function fetch_library()
  local user_id = resolve_user_id()
  local fields = "&Fields=ChildCount,RunTimeTicks,Album,Artists,AlbumArtist"
  local playlists_data = request(user_items_path(user_id,
    "IncludeItemTypes=Playlist&Recursive=true&SortBy=SortName&Limit=200" .. fields))
  local albums_data = request(user_items_path(user_id,
    "IncludeItemTypes=MusicAlbum&Recursive=true&SortBy=SortName&Limit=200" .. fields))
  local artists_data = request(user_items_path(user_id,
    "IncludeItemTypes=MusicArtist&Recursive=true&SortBy=SortName&Limit=200" .. fields))
  local liked_count = 0
  local liked_ok, liked_data = pcall(request, user_items_path(user_id,
    "Filters=IsFavorite&IncludeItemTypes=Audio&Recursive=true&Limit=1"))
  if liked_ok and type(liked_data) == "table" then
    liked_count = math.max(0, tonumber(liked_data.TotalRecordCount) or
      (type(liked_data.Items) == "table" and #liked_data.Items or 0))
  else
    log_safe("Не удалось получить избранные треки Jellyfin: " .. tostring(liked_data))
  end
  local playlists = parse_collection_items(playlists_data, "playlist")
  local albums = parse_collection_items(albums_data, "album")
  local artists = parse_collection_items(artists_data, "artist")
  local sections = {}
  for _, album in ipairs(albums) do
    sections[#sections + 1] = {
      id = album.ID,
      label = "Альбом: " .. album.Title .. (album.Author ~= "" and " — " .. album.Author or ""),
      icon = "music",
      kind = "playlist",
      count = tonumber(album.Count) > 0 and album.Count or nil,
    }
  end
  for _, artist in ipairs(artists) do
    sections[#sections + 1] = {
      id = artist.ID,
      label = "Исполнитель: " .. artist.Title,
      icon = "mic",
      kind = "playlist",
      count = tonumber(artist.Count) > 0 and artist.Count or nil,
    }
  end
  return {
    liked = liked_count > 0,
    liked_count = liked_count,
    sections = array_or_empty(sections),
    playlists = array_or_empty(playlists),
    albums = array_or_empty(albums),
    artists = array_or_empty(artists),
  }
end

local function fetch_random()
  local data = request("/Items?IncludeItemTypes=Audio&Recursive=true&SortBy=Random&Limit=50&Fields=RunTimeTicks,Genres,Album,Artists,AlbumArtist")
  local tracks = parse_items(data)
  if #tracks == 0 then error("В медиатеке Jellyfin не найдены аудиотреки") end
  return tracks
end

local function fill_queue()
  if #state.queue >= 25 then return end
  local tracks = fetch_random()
  local seen = {}
  for _, track in ipairs(state.queue) do seen[track.ID] = true end
  if state.track then seen[state.track.ID] = true end
  for _, track in ipairs(tracks) do
    if not seen[track.ID] and #state.queue < 50 then
      seen[track.ID] = true
      state.queue[#state.queue + 1] = track
    end
  end
end

local function stream_url(track, offset)
  local query = "audioCodec=mp3&ApiKey=" .. encode(active_token())
  local ticks = math.max(0, math.floor((tonumber(offset) or 0) * 10000000))
  if ticks > 0 then query = query .. "&StartTimeTicks=" .. tostring(ticks) end
  return base_url() .. "/Audio/" .. encode(track.ID) .. "/stream.mp3?" .. query
end

local function stop_audio()
  if jarvis.audio and jarvis.audio.stop then
    pcall(jarvis.audio.stop)
  end
  state.audio_generation = nil
end

local function reset_playback()
  stop_audio()
  state.phase = "idle"
  state.track = nil
  state.pos = 0
  state.dur = 0
  state.offset = 0
end

local function start_track(track, offset)
  offset = math.max(0, tonumber(offset) or 0)
  state.track = track
  state.offset = offset
  state.pos = offset
  state.dur = tonumber(track.Duration) or 0
  state.phase = "buffering"
  state.error = ""
  state.transitioned = false

  local ok, result = pcall(jarvis.audio.play, stream_url(track, offset), {
    start_sec = offset,
    duration = math.max(0, state.dur - offset),
  })
  if not ok then
    state.phase = "idle"
    state.error = redact_secret(result)
    error(state.error)
  end
  if type(result) == "table" then
    state.audio_generation = tonumber(result.generation)
  end
  return track
end

local function remember_current()
  if state.track and state.track.ID ~= "" then
    state.prev_stack[#state.prev_stack + 1] = state.track
    if #state.prev_stack > 50 then table.remove(state.prev_stack, 1) end
  end
end

local function shuffle_list(list)
  for i = #list, 2, -1 do
    local j = math.random(i)
    list[i], list[j] = list[j], list[i]
  end
end

local function shuffle_queue()
  shuffle_list(state.queue)
end

local function next_track(autofill)
  if #state.queue == 0 and autofill and state.radio then fill_queue() end
  local track = table.remove(state.queue, 1)
  if not track then
    reset_playback()
    return nil
  end
  remember_current()
  return start_track(track, 0)
end

local function current_position()
  if state.phase == "playing" or state.phase == "buffering" then
    local ok, audio_state = pcall(jarvis.audio.state)
    if ok and type(audio_state) == "table"
      and (state.audio_generation == nil or tonumber(audio_state.generation) == state.audio_generation) then
      local relative = tonumber(audio_state.pos)
      if relative then state.pos = state.offset + math.max(0, relative) end
      local duration = tonumber(audio_state.dur)
      -- Jellyfin metadata is the total track duration; audio.state().dur may be only the remaining stream duration after a seek.
      if state.dur <= 0 and duration and duration > 0 then state.dur = state.offset + duration end
    end
  end
  return math.max(0, tonumber(state.pos) or 0)
end

local function remote_state()
  local active = state.track ~= nil and state.phase ~= "idle"
  local track = active and state.track or {
    ID = "", Title = "", Author = "", Album = "", Art = "", Url = "", Duration = 0
  }
  local status
  if state.error ~= "" then
    status = state.error
  elseif state.phase == "paused" then
    status = "На паузе «" .. track.Title .. "»"
  elseif state.phase == "playing" or state.phase == "buffering" then
    status = "Играет «" .. track.Title .. "»"
  else
    status = "Сейчас ничего не играет"
  end
  return {
    playing = state.phase == "playing" or state.phase == "buffering",
    active = active,
    paused = state.phase == "paused",
    proposal = false,
    personal_search = false,
    ["repeat"] = state.repeat_mode == "one",
    cur = track,
    pos = active and current_position() or 0,
    status = status,
  }
end

local function build_snapshot()
  local active = state.track ~= nil and state.phase ~= "idle"
  local next_tracks = {}
  for _, track in ipairs(state.queue) do
    next_tracks[#next_tracks + 1] = track
    if #next_tracks >= 50 then break end
  end
  local track = active and state.track or {
    ID = "", Title = "", Author = "", Album = "", Art = "", Url = "", Duration = 0
  }
  return {
    source = "jellyfin",
    source_name = "Jellyfin",
    playing = state.phase == "playing" or state.phase == "buffering",
    paused = state.phase == "paused",
    loading = state.phase == "buffering",
    track = track,
    album = active and track.Album or "",
    cover = active and track.Art or "",
    link = active and track.Url or "",
    pos = active and current_position() or 0,
    dur = active and state.dur or 0,
    next = array_or_empty(next_tracks),
    queue = #state.queue,
    wave = false,
    can_reorder = true,
    repeat_mode = state.repeat_mode,
    shuffle = state.shuffle,
    radio = state.radio,
    ["repeat"] = state.repeat_mode == "one",
    can_like = false,
    liked_ids = empty_array(),
    history = empty_array(),
    error = state.error,
  }
end

local function reply(value)
  return { state = remote_state(), value = value }
end

local function handle_audio_error(message)
  state.error = redact_secret(trim(message) ~= "" and trim(message) or "Ошибка воспроизведения")
  state.consecutive_errors = state.consecutive_errors + 1
  log_safe("Jellyfin: " .. state.error)
  if state.consecutive_errors >= 3 then
    state.queue = {}
    reset_playback()
    state.error = "Воспроизведение остановлено после трёх ошибок подряд: " .. state.error
    return
  end
  local ok, err = pcall(next_track, true)
  if not ok then
    reset_playback()
    state.error = redact_secret(err)
  end
end

local function poll_audio()
  if state.phase ~= "playing" and state.phase ~= "buffering" then return end
  if not jarvis.audio or not jarvis.audio.state then return end

  local ok, audio_state = pcall(jarvis.audio.state)
  if not ok or type(audio_state) ~= "table" then
    handle_audio_error(ok and "Аудиодвижок вернул некорректное состояние" or audio_state)
    return
  end
  if state.audio_generation ~= nil and tonumber(audio_state.generation) ~= state.audio_generation then
    return
  end
  if state.transitioned then return end

  local relative_pos = tonumber(audio_state.pos)
  if relative_pos then state.pos = state.offset + math.max(0, relative_pos) end
  local duration = tonumber(audio_state.dur)
  -- Preserve the total duration from Jellyfin; the decoder may report remaining stream time.
  if state.dur <= 0 and duration and duration > 0 then state.dur = state.offset + duration end

  local audio_error = redact_secret(audio_state.error)
  if audio_error ~= "" then
    state.transitioned = true
    handle_audio_error(audio_error)
  elseif audio_state.ended == true or (state.dur > 0 and state.pos >= state.dur - 1) then
    state.transitioned = true
    state.consecutive_errors = 0
    if state.repeat_mode == "one" and state.track then
      local ok_repeat, err = pcall(start_track, state.track, 0)
      if not ok_repeat then
        reset_playback()
        state.error = redact_secret(err)
      end
    else
      if state.repeat_mode == "all" and state.track then
        state.queue[#state.queue + 1] = state.track
      end
      local ok_next, err = pcall(next_track, true)
      if not ok_next then
        reset_playback()
        state.error = redact_secret(err)
      end
    end
  elseif audio_state.playing or audio_state.buffering then
    state.phase = audio_state.buffering and "buffering" or "playing"
    state.consecutive_errors = 0
  end
end

local function on_tick()
  local ok, err = pcall(poll_audio)
  if not ok then
    reset_playback()
    state.error = redact_secret(err)
    log_safe("Jellyfin: " .. state.error)
  end
end

function init()
  apply_settings(false)
  load_saved_auth()
  if state.poll_timer then pcall(jarvis.timers.cancel, state.poll_timer) end
  state.poll_timer = jarvis.timers.every(1000, on_tick)
end

function configure()
  -- YaJarvis обновляет jarvis.settings до вызова configure.
  cancel_quick_connect_timer()
  quick_connect.secret = ""
  quick_connect.code = ""
  apply_settings(true)
  load_saved_auth()
end

function stop()
  cancel_quick_connect_timer()
  quick_connect.secret = ""
  quick_connect.code = ""
  if state.poll_timer then
    pcall(jarvis.timers.cancel, state.poll_timer)
    state.poll_timer = nil
  end
  reset_playback()
end

function volume(req)
  req = type(req) == "table" and req or {}
  local value = tonumber(req.v)
  if value and jarvis.audio and jarvis.audio.set_gain then
    jarvis.audio.set_gain(math.max(0, math.min(1, value)))
  end
  return true
end

function music(req)
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}

  if op == "state" then
    return reply(remote_state())
  elseif op == "snapshot" then
    return reply(build_snapshot())
  elseif op == "play" then
    if state.phase == "paused" and state.track then
      start_track(state.track, state.pos)
    elseif state.phase == "idle" then
      if state.radio then fill_queue() end
      next_track(false)
    end
    return reply(state.track)
  elseif op == "pause" then
    if state.phase == "playing" or state.phase == "buffering" then
      state.pos = current_position()
      stop_audio()
      state.phase = "paused"
    end
    return reply(remote_state())
  elseif op == "resume" then
    if state.phase == "paused" and state.track then start_track(state.track, state.pos) end
    return reply(remote_state())
  elseif op == "stop" then
    state.queue = {}
    state.prev_stack = {}
    reset_playback()
    state.error = ""
    state.consecutive_errors = 0
    return reply(remote_state())
  elseif op == "next" then
    return reply(next_track(true))
  elseif op == "prev" then
    local previous = table.remove(state.prev_stack)
    if not previous then
      if not state.track then error("Нет предыдущего трека") end
      previous = state.track
    else
      if state.track then state.queue[1] = state.track end
    end
    return reply(start_track(previous, 0))
  elseif op == "seek" then
    if not state.track or state.phase == "idle" then error("Сейчас ничего не играет") end
    local current = current_position()
    local delta = tonumber(args.delta)
    if delta == nil then delta = 0 end
    local target = args.abs == true and delta or (current + delta)
    target = math.max(0, target)
    if state.dur > 1 then target = math.min(target, state.dur - 1) end
    return reply(start_track(state.track, target))
  elseif op == "repeat" then
    local mode = trim(args.mode)
    if mode == "" then
      if args.on == false then mode = "off"
      elseif args.on == true then mode = "one"
      else mode = state.repeat_mode == "one" and "off" or "one" end
    end
    if mode ~= "off" and mode ~= "one" and mode ~= "all" then error("Неверный режим повтора") end
    state.repeat_mode = mode
    return reply(mode)
  elseif op == "radio" then
    local on = args.on
    if on == nil then on = not state.radio end
    state.radio = on == true
    return reply(state.radio)
  elseif op == "shuffle" then
    local on = args.on
    if on == nil then on = not state.shuffle end
    state.shuffle = on == true
    if state.shuffle then shuffle_queue() end
    return reply(state.shuffle)
  elseif op == "queue_move" then
    local from, to = tonumber(args.index), tonumber(args.to)
    if not from or not to or from < 0 or to < 0 or from ~= math.floor(from) or to ~= math.floor(to)
      or from >= #state.queue or to >= #state.queue then error("Неверная позиция очереди") end
    if type(args.expected) == "string" and state.queue[from + 1].ID ~= args.expected then
      error("Очередь уже изменилась")
    end
    if type(args.target) == "string" and state.queue[to + 1].ID ~= args.target then
      error("Очередь уже изменилась")
    end
    local item = table.remove(state.queue, from + 1)
    table.insert(state.queue, to + 1, item)
    return reply(build_snapshot())
  elseif op == "queue_remove" or op == "unqueue" then
    local index = tonumber(args.index)
    if not index or index < 0 or index ~= math.floor(index) or index >= #state.queue then
      error("Неверная позиция очереди")
    end
    if type(args.expected) == "string" and state.queue[index + 1].ID ~= args.expected then
      error("Очередь уже изменилась")
    end
    table.remove(state.queue, index + 1)
    return reply(build_snapshot())
  elseif op == "queue_play" then
    local index = tonumber(args.index)
    if not index or index < 0 or index ~= math.floor(index) or index >= #state.queue then
      error("Неверная позиция очереди")
    end
    if type(args.expected) == "string" and state.queue[index + 1].ID ~= args.expected then
      error("Очередь уже изменилась")
    end
    local selected = table.remove(state.queue, index + 1)
    remember_current()
    return reply(start_track(selected, 0))
  elseif op == "queue_clear" then
    state.queue = {}
    return reply(build_snapshot())
  elseif op == "library" then
    return reply(fetch_library())
  elseif op == "playlist_items" then
    local items, title = collection_tracks(args.id)
    return reply({ items = array_or_empty(items), tracks = array_or_empty(items), title = title })
  elseif op == "play_playlist" then
    local items = collection_tracks(args.id)
    if #items == 0 then error("В коллекции Jellyfin нет аудиотреков") end
    if args.shuffle == true then shuffle_list(items) end
    local index = math.floor(tonumber(args.index) or 0)
    if index < 0 or index >= #items then error("Неверная позиция в коллекции") end
    if args.queue == true and state.phase ~= "idle" then
      for i = index + 1, #items do state.queue[#state.queue + 1] = items[i] end
      return reply(build_snapshot())
    end
    local selected = items[index + 1]
    state.queue = {}
    for i = index + 2, #items do state.queue[#state.queue + 1] = items[i] end
    remember_current()
    return reply(start_track(selected, 0))
  elseif op == "search" then
    local query = trim(args.query)
    if query == "" then error("Введите поисковый запрос") end
    local data = request("/Items?SearchTerm=" .. encode(query)
      .. "&IncludeItemTypes=Audio&Recursive=true&Limit=50"
      .. "&Fields=RunTimeTicks,Album,Artists,AlbumArtist")
    return reply({ items = array_or_empty(parse_items(data)) })
  elseif op == "play_id" then
    local id = trim(args.id)
    if id == "" then error("Не указан id трека") end
    local data = request("/Items/" .. encode(id)
      .. "?Fields=RunTimeTicks,Album,Artists,AlbumArtist")
    local tracks = parse_items({ Items = { data } })
    if #tracks == 0 then error("Аудиотрек не найден") end
    remember_current()
    return reply(start_track(tracks[1], 0))
  elseif op == "enqueue" then
    local id = trim(args.id)
    if id == "" then error("Не указан id трека") end
    local data = request("/Items/" .. encode(id)
      .. "?Fields=RunTimeTicks,Album,Artists,AlbumArtist")
    local tracks = parse_items({ Items = { data } })
    if #tracks == 0 then error("Аудиотрек не найден") end
    state.queue[#state.queue + 1] = tracks[1]
    return reply(build_snapshot())
  elseif op == "volume" then
    volume(args)
    return reply(tonumber(args.v or args.volume))
  end
  error("Операция не поддерживается: " .. op)
end

function command(text)
  local phrase = jarvis.norm(tostring(text or ""))
  if phrase == "перемешай очередь джеллифин"
    or phrase == "перемешай джеллифин"
    or phrase == "включи случайный порядок джеллифин" then
    if #state.queue == 0 then
      return "В очереди Jellyfin нет следующих треков для перемешивания."
    end
    shuffle_queue()
    state.shuffle = true
    return "Перемешал очередь Jellyfin."
  end
  if phrase ~= "включи джеллифин" and phrase ~= "включи радио из медиатеки" then
    return nil
  end
  local ok, err = pcall(function()
    if #state.queue == 0 and state.radio then fill_queue() end
    next_track(false)
  end)
  if not ok then
    reset_playback()
    state.error = redact_secret(err)
    return "Не удалось запустить радио Jellyfin: " .. state.error
  end
  return "Включаю радио из медиатеки Jellyfin."
end

function panel_action(req)
  req = type(req) == "table" and req or {}
  local action = trim(req.action)
  if action == "quick-connect" then
    return begin_quick_connect()
  elseif action == "users" then
    local users = list_users()
    local lines = {}
    for _, user in ipairs(users) do
      if type(user) == "table" and trim(user.Id) ~= "" then
        lines[#lines + 1] = trim(user.Name) .. " — " .. tostring(user.Id)
      end
    end
    if #lines == 0 then return { message = "Jellyfin не вернул пользователей." } end
    return { message = "User ID Jellyfin:\n" .. table.concat(lines, "\n") }
  elseif action ~= "check" then
    error("Неизвестное действие")
  end
  local data = request("/System/Info")
  local name = trim(data.ServerName)
  return {
    message = name ~= "" and ("Связь с Jellyfin установлена: " .. name)
      or "Связь с Jellyfin установлена."
  }
end

return {
  init = init,
  configure = configure,
  stop = stop,
  music = music,
  volume = volume,
  command = command,
  panel_action = panel_action,
}
