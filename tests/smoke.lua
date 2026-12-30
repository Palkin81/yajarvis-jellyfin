-- Offline contract tests for the Jellyfin YaJarvis plugin.
-- Run from ~/yajarvis-test/source with: ../.tools/lua/bin/lua tests/smoke.lua

local function assert_equal(actual, expected, message)
  if actual ~= expected then
    error((message or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
  end
end

local function assert_true(value, message)
  if not value then error(message or "expected true") end
end

local function assert_contains(value, fragment, message)
  assert_true(type(value) == "string" and value:find(fragment, 1, true) ~= nil, message or ("missing " .. fragment))
end

local decoded_empty_arrays = 0
local fetch_calls = {}
local play_calls = {}
local timer_callback
local timer_interval
local timer_cancelled = false
local log_messages = {}
local fail_next_audio_play = false
local audio_generation = 0
local audio_state = { playing = false, buffering = false, ended = false, pos = 0, dur = 0, error = "", generation = 0 }

local tracks = {
  { Id = "track-1", Name = "Track One", Artists = { "Artist One", "Guest Artist" }, Album = "Album One", RunTimeTicks = 300000000 },
  { Id = "track-2", Name = "Track Two", Artists = { "Artist Two" }, Album = "Album Two", RunTimeTicks = 400000000 },
  { Id = "track-3", Name = "Track Three", Artists = { "Artist Three" }, Album = "Album Three", RunTimeTicks = 500000000 },
  { Id = "track-4", Name = "Track Four", Artists = { "Artist Four" }, Album = "Album Four", RunTimeTicks = 600000000 },
  { Id = "track-5", Name = "Track Five", Artists = { "Artist Five" }, Album = "Album Five", RunTimeTicks = 700000000 },
}

jarvis = {
  settings = { url = "http://jellyfin.example.invalid:8096/", api_key = "test-key" },
  fetch = function(url, options)
    fetch_calls[#fetch_calls + 1] = { url = url, options = options }
    if url:find("/System/Info", 1, true) then
      return { ok = true, status = 200, body = "system-info" }
    elseif url:match("/Users$") then
      return { ok = true, status = 200, body = "users" }
    elseif url:find("/Playlists/playlist%-1/Items", 1) then
      return { ok = true, status = 200, body = "playlist-items" }
    elseif url:find("ParentId=album%-1") then
      return { ok = true, status = 200, body = "album-items" }
    elseif url:find("ArtistIds=artist%-1") then
      return { ok = true, status = 200, body = "artist-items" }
    elseif url:find("Filters=IsFavorite", 1, true) then
      return { ok = true, status = 200, body = "liked-items" }
    elseif url:find("IncludeItemTypes=Playlist", 1, true) then
      return { ok = true, status = 200, body = "playlists" }
    elseif url:find("IncludeItemTypes=MusicAlbum", 1, true) then
      return { ok = true, status = 200, body = "albums" }
    elseif url:find("IncludeItemTypes=MusicArtist", 1, true) then
      return { ok = true, status = 200, body = "artists" }
    elseif url:find("/Items/", 1, true) then
      return { ok = true, status = 200, body = "single-item" }
    end
    return { ok = true, status = 200, body = "items" }
  end,
  json = {
    decode = function(body)
      if body == "[]" then
        decoded_empty_arrays = decoded_empty_arrays + 1
        return {}
      elseif body == "system-info" then
        return { ServerName = "Test Jellyfin" }
      elseif body == "single-item" then
        return tracks[2]
      elseif body == "users" then
        return { { Id = "user-1", Name = "Test User" } }
      elseif body == "playlists" then
        return { Items = { { Id = "playlist-1", Name = "Road Trip", ChildCount = 2 } }, TotalRecordCount = 1 }
      elseif body == "albums" then
        return { Items = { { Id = "album-1", Name = "Album One", AlbumArtist = "Artist One", ChildCount = 2 } }, TotalRecordCount = 1 }
      elseif body == "artists" then
        return { Items = { { Id = "artist-1", Name = "Artist One", ChildCount = 5 } }, TotalRecordCount = 1 }
      elseif body == "playlist-items" or body == "album-items" or body == "artist-items" then
        return { Items = { tracks[1], tracks[2] }, TotalRecordCount = 2 }
      elseif body == "liked-items" then
        return { Items = { tracks[3] }, TotalRecordCount = 1 }
      elseif body == "items" then
        return { Items = tracks }
      end
      error("unexpected JSON fixture: " .. tostring(body))
    end,
  },
  audio = {
    play = function(url, options)
      if fail_next_audio_play then
        fail_next_audio_play = false
        error("decoder failed for " .. url)
      end
      audio_generation = audio_generation + 1
      play_calls[#play_calls + 1] = { url = url, options = options }
      audio_state = {
        playing = true, buffering = false, ended = false,
        pos = 0, dur = 30, error = "", generation = audio_generation,
      }
      return { ok = true, generation = audio_generation }
    end,
    stop = function()
      audio_state.playing = false
      audio_state.buffering = false
      return true
    end,
    state = function() return audio_state end,
    set_gain = function(value) jarvis.last_gain = value end,
  },
  timers = {
    every = function(ms, callback)
      timer_interval = ms
      timer_callback = callback
      return "poll-timer"
    end,
    cancel = function(id)
      assert_equal(id, "poll-timer")
      timer_cancelled = true
    end,
  },
  norm = function(value) return tostring(value or ""):lower() end,
  log = function(message) log_messages[#log_messages + 1] = tostring(message) end,
}

local plugin = dofile("main.lua")
plugin.init()
assert_equal(timer_interval, 1000, "audio polling interval")
assert_true(type(timer_callback) == "function", "timer callback registered")
assert_equal(#fetch_calls, 0, "init must not fetch")
print("PASS: settings are loaded from jarvis.settings during init (no configure call)")
print("PASS: one-second audio-state polling is registered")

local check = plugin.panel_action({ action = "check" })
assert_contains(check.message, "Test Jellyfin", "connection check response")
local check_request = fetch_calls[#fetch_calls]
assert_contains(check_request.url, "/System/Info", "authenticated system info endpoint")
assert_equal(check_request.options.headers.Authorization, 'MediaBrowser Token="test-key"', "Authorization header")
print("PASS: connection check uses authenticated /System/Info")

plugin.music({ op = "play" })
assert_equal(#play_calls, 1, "first playback call")
local first_url = play_calls[1].url
assert_contains(first_url, "/Audio/track-1/stream.mp3", "MP3 stream endpoint")
assert_contains(first_url, "audioCodec=mp3", "MP3 codec")
assert_contains(first_url, "ApiKey=test-key", "stream ApiKey")
assert_true(not first_url:find("UserId", 1, true), "stream URL must not contain empty UserId")
assert_equal(fetch_calls[#fetch_calls].options.headers.Authorization, 'MediaBrowser Token="test-key"', "Items API authorization")
assert_true(not fetch_calls[#fetch_calls].url:find("api_key", 1, true), "JSON API must not put key in query")
local snapshot = plugin.music({ op = "snapshot" })
assert_equal(snapshot.value.track.Author, "Artist One", "Artists string-array parsing")
assert_equal(snapshot.state.cur.ID, "track-1", "remote state current track")
assert_equal(snapshot.value.source, "jellyfin", "snapshot source")
assert_true(type(snapshot.value.next) == "table", "snapshot next array")
assert_equal(snapshot.value.repeat_mode, "off", "initial repeat mode")
assert_true(snapshot.value.can_reorder, "queue supports reordering")
assert_true(decoded_empty_arrays > 0, "empty arrays must be decoded from []")
print("PASS: stream URL, modern auth, Artists strings and snapshot contract")


audio_state = { playing = true, buffering = false, ended = false, pos = 12, dur = 30, error = "", generation = audio_generation }
timer_callback()
assert_equal(plugin.music({ op = "state" }).state.pos, 12, "position from audio.state")
print("PASS: position is read from audio.state")

audio_state = { playing = false, buffering = false, ended = true, pos = 30, dur = 30, error = "", generation = audio_generation }
timer_callback()
assert_equal(#play_calls, 2, "next track after ended")
assert_contains(play_calls[2].url, "/Audio/track-2/stream.mp3", "next stream")
print("PASS: ended from audio.state advances queue")

local count_before_pos_end = #play_calls
audio_state = { playing = true, buffering = false, ended = false, pos = 39, dur = 40, error = "", generation = audio_generation }
timer_callback()
assert_equal(#play_calls, count_before_pos_end + 1, "position threshold advances without ended")
local count_after_pos_end = #play_calls
timer_callback()
assert_equal(#play_calls, count_after_pos_end, "one transition only for a track")
print("PASS: pos >= dur - 1 advances once even when ended is false")

audio_state = { playing = true, buffering = false, ended = false, pos = 17, dur = 40, error = "", generation = audio_generation }
plugin.music({ op = "pause" })
assert_equal(plugin.music({ op = "state" }).state.pos, 17, "pause position")
plugin.music({ op = "resume" })
assert_equal(#play_calls, 4, "resume starts a fresh stream")
assert_contains(play_calls[4].url, "StartTimeTicks=170000000", "resume stream offset")
assert_equal(play_calls[4].options.start_sec, 17, "resume passes start offset to audio engine")
audio_state = { playing = true, buffering = false, ended = false, pos = 3, dur = 23, error = "", generation = audio_generation }
timer_callback()
assert_equal(plugin.music({ op = "state" }).state.pos, 20, "offset plus decoder position")
print("PASS: resume uses StartTimeTicks and position includes offset")

audio_state = { playing = true, buffering = false, ended = false, pos = 4, dur = 23, error = "", generation = audio_generation }
plugin.music({ op = "seek", args = { delta = 5 } })
assert_contains(play_calls[#play_calls].url, "StartTimeTicks=260000000", "relative seek offset")
assert_equal(play_calls[#play_calls].options.start_sec, 26, "relative seek passes offset to audio engine")
assert_equal(plugin.music({ op = "snapshot" }).value.dur, 50, "seek preserves Jellyfin track duration")
plugin.music({ op = "seek", args = { delta = 999, abs = true } })
assert_contains(play_calls[#play_calls].url, "StartTimeTicks=490000000", "absolute seek clamp")
assert_equal(play_calls[#play_calls].options.start_sec, 49, "absolute seek passes clamped offset to audio engine")
print("PASS: relative and absolute seek reach the audio engine")

plugin.music({ op = "repeat", args = { on = true } })
assert_equal(plugin.music({ op = "snapshot" }).value.repeat_mode, "one", "repeat on maps to one")
audio_state = { playing = false, buffering = false, ended = true, pos = 49, dur = 50, error = "", generation = audio_generation }
local repeat_count = #play_calls
timer_callback()
assert_equal(#play_calls, repeat_count + 1, "repeat one restarts current track")
assert_contains(play_calls[#play_calls].url, "/Audio/track-3/stream.mp3", "repeat one current track")
plugin.music({ op = "repeat", args = { mode = "all" } })
assert_equal(plugin.music({ op = "snapshot" }).value.repeat_mode, "all", "repeat all")
audio_state = { playing = false, buffering = false, ended = true, pos = 49, dur = 50, error = "", generation = audio_generation }
local all_count = #play_calls
timer_callback()
assert_equal(#play_calls, all_count + 1, "repeat all advances queue")
assert_contains(play_calls[#play_calls].url, "/Audio/track-4/stream.mp3", "repeat all next queued track")
plugin.music({ op = "repeat", args = { mode = "off" } })
plugin.music({ op = "shuffle", args = { on = true } })
assert_equal(plugin.music({ op = "snapshot" }).value.shuffle, true, "shuffle enabled")
plugin.music({ op = "shuffle", args = { on = false } })
plugin.music({ op = "radio", args = { on = false } })
assert_equal(plugin.music({ op = "snapshot" }).value.radio, false, "radio mode disabled")
plugin.music({ op = "radio", args = { on = true } })
assert_equal(plugin.music({ op = "snapshot" }).value.radio, true, "radio mode enabled")
local shuffle_command = plugin.command("перемешай очередь джеллифин")
assert_equal(shuffle_command, "Перемешал очередь Jellyfin.", "voice command shuffles Jellyfin queue")
assert_equal(plugin.music({ op = "snapshot" }).value.shuffle, true, "voice shuffle command updates snapshot")
assert_equal(plugin.command("перемешай очередь"), nil, "shuffle command does not intercept other providers")
print("PASS: repeat modes, shuffle operation and explicit voice command")

plugin.music({ op = "queue_move", args = { index = 0, to = 1 } })
local selected_id = plugin.music({ op = "snapshot" }).value.next[1].ID
local before_queue_play = #play_calls
plugin.music({ op = "queue_play", args = { index = 0 } })
assert_equal(#play_calls, before_queue_play + 1, "queue selection starts stream")
assert_contains(play_calls[#play_calls].url, "/Audio/" .. selected_id .. "/stream.mp3", "selected queue track")
plugin.music({ op = "queue_remove", args = { index = 0 } })
plugin.music({ op = "enqueue", args = { id = "track-2" } })
local search = plugin.music({ op = "search", args = { query = "Track" } })
assert_equal(search.value.items[1].ID, "track-1", "search results")
plugin.music({ op = "play_id", args = { id = "track-2" } })
assert_contains(play_calls[#play_calls].url, "/Audio/track-2/stream.mp3", "play selected search result")
plugin.music({ op = "queue_clear" })
assert_equal(plugin.music({ op = "snapshot" }).value.queue, 0, "queue clear")
print("PASS: search, direct selection and queue controls")

plugin.music({ op = "next" })
local after_next = play_calls[#play_calls].url
plugin.music({ op = "prev" })
assert_true(play_calls[#play_calls].url ~= after_next, "previous restores preceding track")
print("PASS: previous track navigation")

for i = 1, 3 do
  audio_state = {
    playing = false, buffering = false, ended = true,
    pos = 1, dur = 30, error = "decoder failure " .. i, generation = audio_generation,
  }
  timer_callback()
end
assert_equal(plugin.music({ op = "state" }).state.active, false, "three errors stop playback")
assert_contains(plugin.music({ op = "state" }).state.status, "трёх ошибок", "three-error stop message")
print("PASS: three consecutive audio errors stop playback")

-- Restart after the three-error stop, then inject a decoder error containing the stream URL.
plugin.music({ op = "play" })
audio_state = {
  playing = false, buffering = false, ended = false, pos = 0, dur = 30,
  error = "stream failed: " .. play_calls[#play_calls].url,
  generation = audio_generation,
}
timer_callback()
assert_true(#log_messages > 0, "audio error should be logged")
local last_log = log_messages[#log_messages]
assert_true(not last_log:find("test-key", 1, true), "raw API key leaked into log")
assert_contains(last_log, "ApiKey=***", "masked ApiKey in log")
assert_true(not plugin.music({ op = "state" }).state.status:find("test-key", 1, true), "raw API key leaked into state message")
print("PASS: URL-bearing decoder errors redact ApiKey in logs and state")

-- A play() failure may itself include the stream URL.
fail_next_audio_play = true
local ok_play, play_error = pcall(plugin.music, { op = "next" })
assert_true(not ok_play, "injected play failure should be returned")
assert_true(not tostring(play_error):find("test-key", 1, true), "raw API key leaked from play error")
assert_contains(tostring(play_error), "ApiKey=***", "masked ApiKey in play error")
local failed_state = plugin.music({ op = "state" }).state
assert_true(not failed_state.status:find("test-key", 1, true), "raw API key leaked into failed state")
assert_contains(failed_state.status, "ApiKey=***", "masked ApiKey in failed state")
print("PASS: audio.play URL errors are redacted in return value and state")

local library = plugin.music({ op = "library" }).value
assert_equal(library.playlists[1].ID, "playlist-1", "library playlist ID")
assert_equal(library.playlists[1].Title, "Road Trip", "library playlist title")
assert_equal(library.albums[1].ID, "album:album-1", "library album ID")
assert_equal(library.artists[1].ID, "artist:artist-1", "library artist ID")
assert_equal(library.liked_count, 1, "library favorite count")
assert_equal(library.sections[1].id, "album:album-1", "album is a browsable tree section")
assert_equal(library.sections[2].id, "artist:artist-1", "artist is a browsable tree section")
assert_true(fetch_calls[#fetch_calls].url:find("/Users/user-1/Items?", 1, true) ~= nil, "library uses resolved user ID")
local users_action = plugin.panel_action({ action = "users" })
assert_contains(users_action.message, "user-1", "user ID helper action")
local playlist_items = plugin.music({ op = "playlist_items", args = { id = "playlist-1" } }).value
assert_equal(playlist_items.tracks[2].ID, "track-2", "playlist item order")
assert_equal(plugin.music({ op = "playlist_items", args = { id = "album:album-1" } }).value.items[1].ID, "track-1", "album items")
assert_equal(plugin.music({ op = "playlist_items", args = { id = "artist:artist-1" } }).value.items[2].ID, "track-2", "artist items")
assert_equal(plugin.music({ op = "playlist_items", args = { id = "liked" } }).value.title, "Мне нравится", "favorite items")
local before_collection_play = #play_calls
plugin.music({ op = "play_playlist", args = { id = "playlist-1", index = 0 } })
assert_equal(#play_calls, before_collection_play + 1, "playlist playback starts selected item")
assert_contains(play_calls[#play_calls].url, "/Audio/track-1/stream.mp3", "playlist starts at selected index")
assert_equal(plugin.music({ op = "snapshot" }).value.next[1].ID, "track-2", "playlist queues remaining items")
print("PASS: Jellyfin library, playlists, albums, artists, favorites and collection playback")

plugin.stop()
assert_true(timer_cancelled, "poll timer cancelled on stop")
print("PASS: stop cancels polling timer")
print("All Jellyfin contract tests passed.")
