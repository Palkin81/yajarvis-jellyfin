-- Offline contract tests for the Jellyfin YaJarvis plugin.
-- Run with: lua tests/smoke.lua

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
      elseif body == "items" then
        return { Items = tracks }
      end
      error("unexpected JSON fixture: " .. tostring(body))
    end,
  },
  audio = {
    play = function(url, options)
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
  log = function() end,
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

audio_state = { playing = true, buffering = false, ended = false, pos = 17, dur = 40, error = "", generation = audio_generation }
plugin.music({ op = "pause" })
assert_equal(plugin.music({ op = "state" }).state.pos, 17, "pause position")
plugin.music({ op = "resume" })
assert_equal(#play_calls, 3, "resume starts a fresh stream")
assert_contains(play_calls[3].url, "StartTimeTicks=170000000", "resume stream offset")
audio_state = { playing = true, buffering = false, ended = false, pos = 3, dur = 23, error = "", generation = audio_generation }
timer_callback()
assert_equal(plugin.music({ op = "state" }).state.pos, 20, "offset plus decoder position")
print("PASS: resume uses StartTimeTicks and position includes offset")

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

plugin.stop()
assert_true(timer_cancelled, "poll timer cancelled on stop")
print("PASS: stop cancels polling timer")
print("All Jellyfin contract tests passed.")
