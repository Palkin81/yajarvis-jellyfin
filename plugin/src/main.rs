use base64::{Engine as _, engine::general_purpose::STANDARD};
use jarvis_jellyfin::{Config, JellyfinClient, Track, decode_mp3};
use jarvis_plugin_sdk::process::{self, HostLink};
use jarvis_plugin_sdk::{Map, Plugin, Response, Value, json};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex, RwLock, atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering}};
use std::time::{Duration, Instant};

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
}

impl Inner {
    fn client(&self) -> Result<JellyfinClient, String> {
        JellyfinClient::new(self.config.read().map_err(|_| "Настройки Jellyfin недоступны.")?.clone())
    }

    fn state(&self) -> Value {
        let p = self.playback.lock().unwrap_or_else(|e| e.into_inner()).clone();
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
            "repeat": false,
            "cur": cur,
            "pos": pos,
            "dur": p.duration,
            "status": status,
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
            "repeat_mode": "off",
            "shuffle": false,
            "radio": true,
            "repeat": false,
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
        *self.playback.lock().unwrap_or_else(|e| e.into_inner()) = Playback::default();
        self.pcm_end().await;
        self.publish().await;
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
                let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
                p.active = false;
                p.error = error;
                drop(p);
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
                let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
                p.error = error;
                p.active = false;
                drop(p);
                inner.publish().await;
                break;
            }
        };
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
        let mut p = inner.playback.lock().unwrap_or_else(|e| e.into_inner());
        p.pos = p.duration;
        p.started = None;
        drop(p);
        inner.publish().await;
    }
}

struct JellyfinPlugin { inner: Arc<Inner> }

impl JellyfinPlugin {
    fn new(settings: &Map<String, Value>, host: HostLink) -> Self {
        Self {
            inner: Arc::new(Inner {
                config: RwLock::new(Config::from_settings(settings)),
                host,
                queue: Mutex::new(VecDeque::new()),
                playback: Mutex::new(Playback::default()),
                generation: AtomicU64::new(0),
                paused: AtomicBool::new(false),
                volume: AtomicU32::new(1.0f32.to_bits()),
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
                self.inner.start();
                let state = self.inner.state();
                Ok(json!({"value": state["cur"], "state": state}))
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

    async fn panel_action(&self, params: Value) -> Result<Value, String> {
        if params.get("action").and_then(Value::as_str) != Some("check") {
            return Err("Неизвестное действие панели.".into());
        }
        let client = self.inner.client()?;
        let message = client.check().await?;
        Ok(json!({"message": message}))
    }
}

impl Plugin for JellyfinPlugin {
    fn configure(&self, settings: Map<String, Value>) {
        *self.inner.config.write().unwrap_or_else(|e| e.into_inner()) = Config::from_settings(&settings);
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
