use base64::{Engine as _, engine::general_purpose::STANDARD};
use jarvis_jellyfin::{Config, JellyfinClient, Track, decode_mp3};
use jarvis_plugin_sdk::process::{self, HostLink};
use jarvis_plugin_sdk::{Map, Plugin, Response, Value, json};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex, RwLock, atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering}};
use std::time::{Duration, Instant};
use std::path::PathBuf;
use std::io::Write;
use zeroize::Zeroize;

#[derive(Clone)]
struct Playback {
    active: bool,
    paused: bool,
    track: Option<Track>,
    pos: f64,
    started: Option<Instant>,
    duration: f64,
    error: String,
}

impl Default for Playback {
    fn default() -> Self {
        Self { active: false, paused: false, track: None, pos: 0.0, started: None, duration: 0.0, error: String::new() }
    }
}

struct Inner {
    config: RwLock<Config>,
    host: HostLink,
    queue: Mutex<VecDeque<Track>>,
    playback: Mutex<Playback>,
    generation: AtomicU64,
    paused: AtomicBool,
    volume: AtomicU32,
    auto_fill: AtomicBool,
    shuffle: AtomicBool,
    repeat_mode: Mutex<String>,
    seek_bits: AtomicU64,
    history: Mutex<VecDeque<Track>>,
    data_dir: PathBuf,
    quick_connect_secret: Mutex<Option<String>>,
    pending_login_username: Mutex<Option<String>>,
}

impl Inner {
    fn client(&self) -> Result<JellyfinClient, String> {
        JellyfinClient::new(self.config.read().map_err(|_| "Настройки Jellyfin недоступны.")?.clone())
    }

    fn state(&self) -> Value {
        let p = self.playback.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let repeat_mode = self.repeat_mode.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let shuffle = self.shuffle.load(Ordering::Acquire);
        let pos = if p.active && !p.paused {
            p.pos + p.started.map(|s| s.elapsed().as_secs_f64()).unwrap_or(0.0)
        } else { p.pos };
        let cur = p.track.as_ref().map(Track::to_json).unwrap_or_else(|| json!({
            "ID": "", "Title": "", "Author": "", "Album": "", "Duration": 0
        }));
        let status = if !p.error.is_empty() { p.error.clone() }
            else if p.paused { format!("На паузе «{}»", cur["Title"].as_str().unwrap_or("")) }
            else if p.active { format!("Играет «{}»", cur["Title"].as_str().unwrap_or("")) }
            else { "Сейчас ничего не играет".into() };
        json!({
            "playing": p.active && !p.paused,
            "active": p.active,
            "paused": p.paused,
            "mixed": true,
            "proposal": false,
            "personal_search": false,
            "repeat": repeat_mode != "off",
            "cur": cur,
            "pos": pos,
            "dur": p.duration,
            "status": status,
            "shuffle": shuffle,
            "error": p.error
        })
    }

    fn snapshot(&self) -> Value {
        let state = self.state();
        let playing = state.get("playing").and_then(Value::as_bool).unwrap_or(false);
        let paused = state.get("paused").and_then(Value::as_bool).unwrap_or(false);
        let active = state.get("active").and_then(Value::as_bool).unwrap_or(false);
        let queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        let next: Vec<Value> = queue.iter().take(50).map(Track::to_json).collect();
        let repeat_mode = self.repeat_mode.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let shuffle = self.shuffle.load(Ordering::Acquire);
        json!({
            "source": "jellyfin",
            "source_name": "Jellyfin",
            "playing": playing,
            "paused": paused,
            "loading": active && !playing && !paused,
            "track": state["cur"],
            "album": state["cur"]["Album"],
            "cover": "",
            "link": "",
            "pos": state["pos"],
            "dur": state["dur"],
            "next": next,
            "queue": queue.len(),
            "wave": false,
            "can_reorder": false,
            "repeat_mode": repeat_mode,
            "shuffle": shuffle,
            "radio": self.auto_fill.load(Ordering::Acquire),
            "repeat": repeat_mode != "off",
            "can_like": false,
            "liked_ids": [],
            "history": [],
            "error": state["error"]
        })
    }

    async fn publish(&self) {
        let _ = self.host.call("music.state", self.state(), Duration::from_secs(3)).await;
    }

    async fn pcm_end(&self) {
        let _ = self.host.call("music.pcm", json!({"first": false, "pcm": ""}), Duration::from_secs(3)).await;
    }

    fn cancel(&self) -> u64 {
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    fn start(self: &Arc<Self>) {
        let generation = self.cancel();
        self.paused.store(false, Ordering::Release);
        let inner = self.clone();
        tokio::spawn(async move { playback_loop(inner, generation).await; });
    }

    async fn stop(&self) {
        self.cancel();
        self.paused.store(false, Ordering::Release);
        self.queue.lock().unwrap_or_else(|e| e.into_inner()).clear();
        self.auto_fill.store(true, Ordering::Release);
        *self.playback.lock().unwrap_or_else(|e| e.into_inner()) = Playback::default();
        self.pcm_end().await;
        self.publish().await;
    }

    fn set_error(&self, error: String) {
        let mut p = self.playback.lock().unwrap_or_else(|e| e.into_inner());
        p.active = false;
        p.error = error;
    }

    fn finish_track(&self, track: &Track) {
        {
            let mut p = self.playback.lock().unwrap_or_else(|e| e.into_inner());
            p.pos = p.duration;
            p.started = None;
        }
        let mut history = self.history.lock().unwrap_or_else(|e| e.into_inner());
        history.push_back(track.clone());
        while history.len() > 50 { history.pop_front(); }
        drop(history);
        let mode = self.repeat_mode.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if mode == "one" {
            self.queue.lock().unwrap_or_else(|e| e.into_inner()).push_front(track.clone());
        } else if mode == "all" {
            self.queue.lock().unwrap_or_else(|e| e.into_inner()).push_back(track.clone());
        }
    }

    fn record_current(&self) -> Option<Track> {
        let track = self.playback.lock().unwrap_or_else(|e| e.into_inner()).track.clone();
        if let Some(track) = track.clone() {
            let mut history = self.history.lock().unwrap_or_else(|e| e.into_inner());
            history.push_back(track.clone());
            while history.len() > 50 { history.pop_front(); }
        }
        track
    }

    fn shuffle_queue(&self) {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        let mut items: Vec<Track> = queue.drain(..).collect();
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64).unwrap_or(0x9e3779b97f4a7c15);
        let mut state = seed.max(1);
        for i in (1..items.len()).rev() {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            let j = (state as usize) % (i + 1);
            items.swap(i, j);
        }
        queue.extend(items);
    }

    fn set_paused(&self, value: bool) {
        self.paused.store(value, Ordering::Release);
        let mut p = self.playback.lock().unwrap_or_else(|e| e.into_inner());
        if p.active {
            if value {
                if let Some(started) = p.started.take() { p.pos += started.elapsed().as_secs_f64(); }
            } else {
                p.started = Some(Instant::now());
            }
            p.paused = value;
        }
    }
}

async fn fill_queue(inner: &Inner) -> Result<(), String> {
    if !inner.auto_fill.load(Ordering::Acquire) { return Ok(()); }
    let len = inner.queue.lock().unwrap_or_else(|e| e.into_inner()).len();
    if len >= 5 { return Ok(()); }
    let tracks = inner.client()?.random_tracks().await?;
    let mut queue = inner.queue.lock().unwrap_or_else(|e| e.into_inner());
    for track in tracks {
        if queue.len() >= 50 { break; }
        if !queue.iter().any(|t| t.id == track.id) {
            queue.push_back(track);
        }
    }
    if queue.is_empty() { return Err("В медиатеке Jellyfin не осталось аудиотреков.".into()); }
    Ok(())
}

async fn playback_loop(inner: Arc<Inner>, generation: u64) {
    loop {
        if inner.generation.load(Ordering::Acquire) != generation { break; }
        if let Err(error) = fill_queue(&inner).await {
            if inner.generation.load(Ordering::Acquire) == generation {
                inner.set_error(error);
                inner.publish().await;
            }
            break;
        }
        let track = inner.queue.lock().unwrap_or_else(|e| e.into_inner()).pop_front();
        let Some(track) = track else { break; };
        {
            let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
            *p = Playback { active: true, paused: false, duration: track.duration, track: Some(track.clone()), ..Playback::default() };
        }
        inner.publish().await;
        let bytes = match inner.client() {
            Ok(client) => client.audio(&track).await,
            Err(e) => Err(e),
        };
        let pcm = match bytes.and_then(decode_mp3) {
            Ok(pcm) => pcm,
            Err(error) => {
                inner.set_error(error);
                inner.publish().await;
                break;
            }
        };
        let seek_seconds = f64::from_bits(inner.seek_bits.swap(0.0f64.to_bits(), Ordering::AcqRel)).max(0.0);
        let start_sample = (seek_seconds * 48_000.0).round() as usize * 2;
        let pcm = pcm.get(start_sample.min(pcm.len())..).unwrap_or(&[]);
        {
            let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
            p.pos = seek_seconds;
            p.started = Some(Instant::now());
        }
        let mut first = true;
        let mut stream_failed = false;
        let mut last_update = Instant::now();
        for chunk in pcm.chunks(4_800) {
            if inner.generation.load(Ordering::Acquire) != generation { break; }
            if inner.paused.load(Ordering::Acquire) {
                if !first { inner.pcm_end().await; first = true; }
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
            let gain = f32::from_bits(inner.volume.load(Ordering::Relaxed)).clamp(0.0, 1.0);
            let mut bytes = Vec::with_capacity(chunk.len() * 2);
            for sample in chunk {
                let value = (*sample as f32 * gain).round().clamp(i16::MIN as f32, i16::MAX as f32) as i16;
                bytes.extend_from_slice(&value.to_le_bytes());
            }
            let encoded = STANDARD.encode(bytes);
            let response = inner.host.call("music.pcm", json!({"first": first, "pcm": encoded}), Duration::from_secs(10)).await;
            if response.is_err() {
                let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
                p.error = "Ядро не приняло аудиоданные Jellyfin.".into();
                p.active = false;
                drop(p);
                stream_failed = true;
                break;
            }
            if inner.generation.load(Ordering::Acquire) != generation { break; }
            let paced = response.as_ref().ok()
                .and_then(|value| value.get("paced"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            first = false;
            if last_update.elapsed() >= Duration::from_secs(1) {
                if let Ok(mut p) = inner.playback.lock() {
                    if p.active && !p.paused { p.pos += last_update.elapsed().as_secs_f64(); p.started = Some(Instant::now()); }
                }
                inner.publish().await;
                last_update = Instant::now();
            }
            if !paced { tokio::time::sleep(Duration::from_millis(50)).await; }
        }
        if inner.generation.load(Ordering::Acquire) == generation { inner.pcm_end().await; }
        if inner.generation.load(Ordering::Acquire) != generation || stream_failed { break; }
        inner.finish_track(&track);
        inner.publish().await;
    }
    if inner.generation.load(Ordering::Acquire) == generation
        && !inner.auto_fill.load(Ordering::Acquire)
        && inner.queue.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
    {
        if let Ok(mut p) = inner.playback.lock() {
            p.active = false;
            p.paused = false;
            p.started = None;
        }
        inner.publish().await;
    }
}

struct JellyfinPlugin { inner: Arc<Inner> }

impl JellyfinPlugin {
    fn new(settings: &Map<String, Value>, host: HostLink) -> Self {
        let data_dir = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        let mut config = Config::from_settings(settings);
        if let Ok(bytes) = std::fs::read(data_dir.join("auth.json")) {
            if let Ok(saved) = serde_json::from_slice::<Value>(&bytes) {
                config.access_token = saved.get("access_token").and_then(Value::as_str).unwrap_or("").to_owned();
                config.user_id = saved.get("user_id").and_then(Value::as_str).unwrap_or("").to_owned();
            }
        }
        Self {
            inner: Arc::new(Inner {
                config: RwLock::new(config),
                host,
                queue: Mutex::new(VecDeque::new()),
                playback: Mutex::new(Playback::default()),
                generation: AtomicU64::new(0),
                paused: AtomicBool::new(false),
                volume: AtomicU32::new(1.0f32.to_bits()),
                auto_fill: AtomicBool::new(true),
                shuffle: AtomicBool::new(false),
                repeat_mode: Mutex::new("off".into()),
                seek_bits: AtomicU64::new(0.0f64.to_bits()),
                history: Mutex::new(VecDeque::new()),
                data_dir,
                quick_connect_secret: Mutex::new(None),
                pending_login_username: Mutex::new(None),
            })
        }
    }

    async fn music(&self, params: Value) -> Result<Value, String> {
        let op = params["op"].as_str().unwrap_or("");
        let args = &params["args"];
        match op {
            "state" => {
                let state = self.inner.state();
                Ok(json!({"value": state, "state": state}))
            }
            "search" => {
                let query = args.get("query").or_else(|| args.get("q")).and_then(Value::as_str).unwrap_or("");
                let results = self.inner.client()?.search(query).await?;
                Ok(json!({"value": results, "state": self.inner.state()}))
            }
            "library" => {
                let client = self.inner.client()?;
                let playlists = client.playlists().await?;
                let albums = client.albums().await?;
                Ok(json!({"value": {
                    "playlists": playlists,
                    "albums": albums,
                    "artists": [],
                    "liked": false,
                    "sections": [
                        {"id": "playlists", "label": "Плейлисты", "kind": "playlist"}
                    ]
                }, "state": self.inner.state()}))
            }
            "playlist_items" => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or("");
                let tracks = self.inner.client()?.playlist_tracks(id).await?;
                let items: Vec<Value> = tracks.iter().map(Track::to_json).collect();
                Ok(json!({"value": {"items": items, "tracks": items, "title": "Плейлист Jellyfin"}, "state": self.inner.state()}))
            }
            "play_playlist" => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or("");
                let tracks = self.inner.client()?.playlist_tracks(id).await?;
                if tracks.is_empty() { return Err("Плейлист Jellyfin пуст.".into()); }
                {
                    let mut queue = self.inner.queue.lock().unwrap_or_else(|e| e.into_inner());
                    *queue = tracks.into();
                }
                self.inner.auto_fill.store(false, Ordering::Release);
                if self.inner.shuffle.load(Ordering::Acquire) { self.inner.shuffle_queue(); }
                self.inner.start();
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
            }
            "album_items" => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or("");
                let tracks = self.inner.client()?.album_tracks(id).await?;
                let items: Vec<Value> = tracks.iter().map(Track::to_json).collect();
                Ok(json!({"value": {"items": items, "tracks": items, "title": "Альбом Jellyfin"}, "state": self.inner.state()}))
            }
            "play_album" => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or("");
                let tracks = self.inner.client()?.album_tracks(id).await?;
                if tracks.is_empty() { return Err("В альбоме Jellyfin нет аудиотреков.".into()); }
                {
                    let mut queue = self.inner.queue.lock().unwrap_or_else(|e| e.into_inner());
                    *queue = tracks.into();
                }
                self.inner.auto_fill.store(false, Ordering::Release);
                if self.inner.shuffle.load(Ordering::Acquire) { self.inner.shuffle_queue(); }
                self.inner.start();
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
            }
            "snapshot" => {
                let snapshot = self.inner.snapshot();
                let state = self.inner.state();
                Ok(json!({"value": snapshot, "state": state}))
            }
            "play" => {
                let p = self.inner.playback.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if p.active && p.paused { self.inner.set_paused(false); self.inner.publish().await; }
                else if !p.active { self.inner.start(); }
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
            }
            "pause" => {
                self.inner.set_paused(true);
                self.inner.pcm_end().await;
                self.inner.publish().await;
                let state = self.inner.state();
                Ok(json!({"value": state, "state": state}))
            }
            "resume" => {
                self.inner.set_paused(false);
                self.inner.publish().await;
                let state = self.inner.state();
                Ok(json!({"value": state, "state": state}))
            }
            "stop" => {
                self.inner.stop().await;
                let state = self.inner.state();
                Ok(json!({"value": state, "state": state}))
            }
            "next" => {
                self.inner.record_current();
                self.inner.start();
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
            }
            "prev" => {
                let current = self.inner.playback.lock().unwrap_or_else(|e| e.into_inner()).track.clone();
                let previous = self.inner.history.lock().unwrap_or_else(|e| e.into_inner()).pop_back();
                {
                    let mut queue = self.inner.queue.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(track) = current { queue.push_front(track); }
                    if let Some(track) = previous { queue.push_front(track); }
                }
                self.inner.seek_bits.store(0.0f64.to_bits(), Ordering::Release);
                self.inner.start();
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
            }
            "seek" => {
                let requested = args.get("pos").or_else(|| args.get("position")).and_then(Value::as_f64).unwrap_or(0.0).max(0.0);
                let current = self.inner.playback.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if let Some(track) = current.track {
                    let target = requested.min(current.duration.max(0.0));
                    self.inner.queue.lock().unwrap_or_else(|e| e.into_inner()).push_front(track);
                    self.inner.seek_bits.store(target.to_bits(), Ordering::Release);
                    self.inner.start();
                }
                let state = self.inner.state();
                Ok(json!({"value": state["pos"], "state": state}))
            }
            "shuffle" => {
                let enabled = args.get("on").or_else(|| args.get("enabled")).and_then(Value::as_bool)
                    .unwrap_or(!self.inner.shuffle.load(Ordering::Acquire));
                self.inner.shuffle.store(enabled, Ordering::Release);
                if enabled { self.inner.shuffle_queue(); }
                let snapshot = self.inner.snapshot();
                let state = self.inner.state();
                Ok(json!({"value": snapshot, "state": state}))
            }
            "repeat" => {
                let requested = args.get("mode").and_then(Value::as_str).map(str::to_owned)
                    .or_else(|| args.get("on").and_then(Value::as_bool).map(|on| if on { "all".into() } else { "off".into() }))
                    .unwrap_or_else(|| {
                        let current = self.inner.repeat_mode.lock().unwrap_or_else(|e| e.into_inner()).clone();
                        if current == "off" { "all".into() } else if current == "all" { "one".into() } else { "off".into() }
                    });
                if !matches!(requested.as_str(), "off" | "all" | "one") {
                    return Err("Режим повтора должен быть off, all или one.".into());
                }
                *self.inner.repeat_mode.lock().unwrap_or_else(|e| e.into_inner()) = requested;
                let snapshot = self.inner.snapshot();
                let state = self.inner.state();
                Ok(json!({"value": snapshot, "state": state}))
            }
            "volume" => {
                if let Some(value) = args.get("v").or_else(|| args.get("volume")).and_then(Value::as_f64) {
                    self.inner.volume.store((value.clamp(0.0, 1.0) as f32).to_bits(), Ordering::Relaxed);
                }
                let state = self.inner.state();
                Ok(json!({"value": args["v"], "state": state}))
            }
            _ => Err("Операция Jellyfin не поддерживается.".into()),
        }
    }

    async fn voice_command(&self, params: Value) -> Value {
        let raw = params.get("text").or_else(|| params.get("phrase")).and_then(Value::as_str).unwrap_or("");
        let phrase = raw.trim().to_lowercase().replace('ё', "е")
            .trim_matches(|c: char| !c.is_alphanumeric()).to_owned();
        if phrase != "включи джеллифин" && phrase != "включи радио из медиатеки" {
            return json!({"status": "declined"});
        }
        self.inner.start();
        json!({"status": "handled", "answer": "Включаю радио из медиатеки Jellyfin."})
    }

    fn save_session(&self, token: String, user_id: String) -> Result<(), String> {
        let data = json!({"access_token": token, "user_id": user_id});
        let path = self.inner.data_dir.join("auth.json");
        let temp = self.inner.data_dir.join("auth.json.tmp");
        let bytes = serde_json::to_vec(&data).map_err(|_| "Не удалось сохранить авторизацию Jellyfin.".to_owned())?;
        #[cfg(unix)] {
            use std::os::unix::fs::OpenOptionsExt;
            let mut file = std::fs::OpenOptions::new().write(true).create(true).truncate(true)
                .mode(0o600).open(&temp)
                .map_err(|_| "Не удалось создать защищённое хранилище авторизации Jellyfin.".to_owned())?;
            file.write_all(&bytes).map_err(|_| "Не удалось сохранить авторизацию Jellyfin.".to_owned())?;
        }
        #[cfg(not(unix))] {
            std::fs::write(&temp, bytes).map_err(|_| "Не удалось сохранить авторизацию Jellyfin.".to_owned())?;
        }
        std::fs::rename(&temp, &path).map_err(|_| "Не удалось сохранить авторизацию Jellyfin.".to_owned())?;
        if let Ok(mut config) = self.inner.config.write() {
            config.access_token = token;
            config.user_id = user_id;
        }
        Ok(())
    }

    fn clear_session(&self) -> Result<(), String> {
        let path = self.inner.data_dir.join("auth.json");
        if path.exists() { std::fs::remove_file(path).map_err(|_| "Не удалось удалить авторизацию Jellyfin.".to_owned())?; }
        if let Ok(mut config) = self.inner.config.write() {
            config.access_token.clear();
            config.user_id.clear();
        }
        Ok(())
    }

    async fn panel_action(&self, mut params: Value) -> Result<Value, String> {
        let action = params.get("action").and_then(Value::as_str).unwrap_or("").to_owned();
        let step = params.get("step").and_then(Value::as_str).unwrap_or("").to_owned();
        let value = params.get("value").and_then(Value::as_str).unwrap_or("").to_owned();
        match action.as_str() {
            "check" => {
                let message = self.inner.client()?.check().await?;
                Ok(json!({"message": message}))
            }
            "quick-connect-start" => {
                let (secret, code) = self.inner.client()?.quick_connect_initiate().await?;
                *self.inner.quick_connect_secret.lock().unwrap_or_else(|e| e.into_inner()) = Some(secret);
                Ok(json!({"message": format!("Код Quick Connect: {code}. Подтвердите его в Jellyfin, затем нажмите «Проверить статус».")}))
            }
            "quick-connect-poll" => {
                let secret = self.inner.quick_connect_secret.lock().unwrap_or_else(|e| e.into_inner()).clone()
                    .ok_or("Сначала запустите Quick Connect.")?;
                let client = self.inner.client()?;
                if !client.quick_connect_status(&secret).await? {
                    return Ok(json!({"message": "Quick Connect ещё не подтверждён."}));
                }
                let (token, user_id) = client.authenticate_quick_connect(&secret).await?;
                self.save_session(token, user_id)?;
                *self.inner.quick_connect_secret.lock().unwrap_or_else(|e| e.into_inner()) = None;
                Ok(json!({"message": "Jellyfin подключён через Quick Connect."}))
            }
            "login" if step.is_empty() => {
                Ok(json!({"prompt": {"step": "username", "type": "text", "label": "Имя пользователя Jellyfin"}}))
            }
            "login" if step == "username" => {
                if value.trim().is_empty() { return Err("Укажите имя пользователя Jellyfin.".into()); }
                *self.inner.pending_login_username.lock().unwrap_or_else(|e| e.into_inner()) = Some(value.trim().to_owned());
                Ok(json!({"prompt": {"step": "password", "type": "password", "label": "Пароль Jellyfin"}}))
            }
            "login" if step == "password" => {
                let username = self.inner.pending_login_username.lock().unwrap_or_else(|e| e.into_inner()).take()
                    .ok_or("Сначала укажите имя пользователя Jellyfin.")?;
                if let Some(object) = params.as_object_mut() {
                    object.insert("value".into(), Value::Null);
                }
                let mut password = value;
                if password.is_empty() { password.zeroize(); return Err("Укажите пароль Jellyfin.".into()); }
                let result = match self.inner.client() {
                    Ok(client) => client.authenticate_by_name(&username, &password).await,
                    Err(error) => Err(error),
                };
                password.zeroize();
                let (token, user_id) = result?;
                self.save_session(token, user_id)?;
                Ok(json!({"message": "Вход в Jellyfin выполнен."}))
            }
            "logout" => {
                self.clear_session()?;
                Ok(json!({"message": "Авторизация Jellyfin удалена."}))
            }
            _ => Err("Неизвестное действие панели.".into()),
        }
    }
}

impl Plugin for JellyfinPlugin {
    fn configure(&self, settings: Map<String, Value>) {
        let mut updated = Config::from_settings(&settings);
        if let Ok(current) = self.inner.config.read() {
            updated.access_token = current.access_token.clone();
            updated.user_id = current.user_id.clone();
        }
        *self.inner.config.write().unwrap_or_else(|e| e.into_inner()) = updated;
        self.inner.cancel();
        self.inner.queue.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }

    fn stop(&self) {
        self.inner.cancel();
    }

    fn request(&self, method: &str, params: Value) -> Response<'_> {
        let method = method.to_owned();
        let inner = self.inner.clone();
        Box::pin(async move {
            match method.as_str() {
                "music" => {
                    let plugin = JellyfinPlugin { inner };
                    plugin.music(params).await
                }
                "voice.command" => {
                    let plugin = JellyfinPlugin { inner };
                    Ok(plugin.voice_command(params).await)
                }
                "panel.action" => {
                    let plugin = JellyfinPlugin { inner };
                    plugin.panel_action(params).await
                }
                "volume" => {
                    if let Some(v) = params.get("v").and_then(Value::as_f64) {
                        inner.volume.store((v.clamp(0.0, 1.0) as f32).to_bits(), Ordering::Relaxed);
                    }
                    Ok(Value::Null)
                }
                _ => Ok(Value::Null),
            }
        })
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let result = process::serve_rpc(|init, host| {
        Ok(Box::new(JellyfinPlugin::new(&init.settings, host)))
    }).await;
    if let Err(error) = result {
        eprintln!("jellyfin plugin process error: {error}");
    }
}
