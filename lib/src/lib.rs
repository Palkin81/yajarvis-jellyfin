use reqwest::{Client, header::{AUTHORIZATION, HeaderValue}};
use serde_json::{Map, Value, json};
use std::io::Cursor;
use symphonia::{
    core::{
        audio::SampleBuffer,
        codecs::DecoderOptions,
        errors::Error as SymphoniaError,
        formats::FormatOptions,
        io::MediaSourceStream,
        meta::MetadataOptions,
        probe::Hint,
    },
    default::{get_codecs, get_probe},
};

#[derive(Clone, Debug)]
pub struct Config {
    pub url: String,
    pub api_key: String,
    pub access_token: String,
    pub user_id: String,
}

impl Config {
    pub fn from_settings(settings: &Map<String, Value>) -> Self {
        Self {
            url: settings.get("url").and_then(Value::as_str).unwrap_or("").trim().trim_end_matches('/').to_owned(),
            api_key: settings.get("api_key").and_then(Value::as_str).unwrap_or("").trim().to_owned(),
            access_token: String::new(),
            user_id: String::new(),
        }
    }

    pub fn validate(&self) -> Result<String, String> {
        let parsed = url::Url::parse(&self.url).map_err(|_| "Укажите корректный адрес Jellyfin (http или https).")?;
        if !matches!(parsed.scheme(), "http" | "https")
            || parsed.host_str().is_none()
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
        {
            return Err("Адрес Jellyfin должен использовать http/https и содержать домен или IP.".into());
        }
        Ok(self.url.trim_end_matches('/').to_owned())
    }
}

#[derive(Clone, Debug)]
pub struct Track {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration: f64,
}

impl Track {
    pub fn to_json(&self) -> Value {
        json!({
            "ID": self.id,
            "Title": self.title,
            "Author": self.artist,
            "Album": self.album,
            "Duration": self.duration,
            "Dur": self.duration,
            "source": "jellyfin"
        })
    }
}

#[derive(Clone)]
pub struct JellyfinClient {
    http: Client,
    config: Config,
}

impl JellyfinClient {
    pub fn new(config: Config) -> Result<Self, String> {
        config.validate()?;
        let http = Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(std::time::Duration::from_secs(60))
            .build()
            .map_err(|_| "Не удалось создать HTTP-клиент Jellyfin.".to_owned())?;
        Ok(Self { http, config })
    }

    fn endpoint(&self, path: &str) -> Result<url::Url, String> {
        let base = self.config.validate()?;
        url::Url::parse(&format!("{base}{path}"))
            .map_err(|_| "Некорректный адрес запроса Jellyfin.".to_owned())
    }

    fn authorization(&self) -> Result<HeaderValue, String> {
        let token = if self.config.access_token.is_empty() {
            &self.config.api_key
        } else {
            &self.config.access_token
        };
        HeaderValue::from_str(&format!("MediaBrowser Token=\"{}\" ", token).trim_end())
            .map_err(|_| "Данные авторизации Jellyfin содержат недопустимые символы.".to_owned())
    }

    async fn auth_json(&self, request: reqwest::RequestBuilder) -> Result<Value, String> {
        let response = request
            .timeout(std::time::Duration::from_secs(15))
            .header(AUTHORIZATION, self.authorization()?)
            .header("Accept", "application/json")
            .send().await.map_err(|_| "Не удалось связаться с сервером Jellyfin.".to_owned())?;
        if !response.status().is_success() {
            return Err(format!("Jellyfin вернул HTTP {}.", response.status().as_u16()));
        }
        response.json().await.map_err(|_| "Jellyfin вернул некорректный JSON.".to_owned())
    }

    fn session_from_json(data: &Value) -> Result<(String, String), String> {
        let token = data.get("AccessToken").and_then(Value::as_str).unwrap_or("").trim();
        let user_id = data.get("User").and_then(|u| u.get("Id")).and_then(Value::as_str).unwrap_or("").trim();
        if token.is_empty() || user_id.is_empty() {
            return Err("Jellyfin не вернул данные авторизации пользователя.".into());
        }
        Ok((token.to_owned(), user_id.to_owned()))
    }

    pub async fn quick_connect_initiate(&self) -> Result<(String, String), String> {
        let url = self.endpoint("/QuickConnect/Initiate")?;
        let mut response = self.http.post(url.clone())
            .timeout(std::time::Duration::from_secs(15))
            .header(AUTHORIZATION, self.authorization()?)
            .header("Accept", "application/json")
            .send().await.map_err(|_| "Не удалось начать Quick Connect в Jellyfin.".to_owned())?;
        if response.status().as_u16() == 404 || response.status().as_u16() == 405 {
            response = self.http.get(url)
                .timeout(std::time::Duration::from_secs(15))
                .header(AUTHORIZATION, self.authorization()?)
                .header("Accept", "application/json")
                .send().await.map_err(|_| "Не удалось начать Quick Connect в Jellyfin.".to_owned())?;
        }
        if !response.status().is_success() {
            return Err(format!("Jellyfin вернул HTTP {} при запуске Quick Connect.", response.status().as_u16()));
        }
        let data: Value = response.json().await.map_err(|_| "Jellyfin вернул некорректный ответ Quick Connect.".to_owned())?;
        let secret = data.get("Secret").and_then(Value::as_str).unwrap_or("").trim();
        let code = data.get("Code").and_then(Value::as_str).unwrap_or("").trim();
        if secret.is_empty() || code.is_empty() {
            return Err("Jellyfin не вернул код Quick Connect.".into());
        }
        Ok((secret.to_owned(), code.to_owned()))
    }

    pub async fn quick_connect_status(&self, secret: &str) -> Result<bool, String> {
        let mut url = self.endpoint("/QuickConnect/Connect")?;
        url.query_pairs_mut().append_pair("secret", secret);
        let data = self.auth_json(self.http.get(url)).await?;
        Ok(data.get("Authenticated").and_then(Value::as_bool).unwrap_or(false))
    }

    pub async fn authenticate_quick_connect(&self, secret: &str) -> Result<(String, String), String> {
        let url = self.endpoint("/Users/AuthenticateWithQuickConnect")?;
        let data = self.auth_json(self.http.post(url).json(&json!({"Secret": secret}))).await?;
        Self::session_from_json(&data)
    }

    pub async fn authenticate_by_name(&self, username: &str, password: &str) -> Result<(String, String), String> {
        let url = self.endpoint("/Users/AuthenticateByName")?;
        let data = self.auth_json(self.http.post(url).json(&json!({"Username": username, "Pw": password}))).await?;
        Self::session_from_json(&data)
    }

    pub fn with_session(&self, token: String, user_id: String) -> Self {
        let mut config = self.config.clone();
        config.access_token = token;
        config.user_id = user_id;
        Self { http: self.http.clone(), config }
    }

    pub async fn check(&self) -> Result<String, String> {
        let response = self.http.get(self.endpoint("/System/Info")?)
            .header(AUTHORIZATION, self.authorization()?)
            .header("Accept", "application/json")
            .send().await.map_err(|_| "Не удалось подключиться к Jellyfin.".to_owned())?;
        if !response.status().is_success() {
            return Err(format!("Jellyfin вернул HTTP {}.", response.status().as_u16()));
        }
        let data: Value = response.json().await
            .map_err(|_| "Jellyfin вернул некорректный JSON.".to_owned())?;
        let name = data.get("ServerName").and_then(Value::as_str).unwrap_or("").trim();
        if name.is_empty() { Ok("Связь с Jellyfin установлена.".into()) }
        else { Ok(format!("Связь с Jellyfin установлена: {name}.")) }
    }

    fn require_user_id(&self) -> Result<&str, String> {
        if self.config.user_id.is_empty() {
            Err("Сначала подключите учётную запись Jellyfin.".into())
        } else {
            Ok(&self.config.user_id)
        }
    }

    fn valid_item_id(id: &str) -> bool {
        !id.is_empty() && id.len() <= 128 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
    }

    fn parse_tracks(data: &Value) -> Result<Vec<Track>, String> {
        let items = data.get("Items").and_then(Value::as_array)
            .ok_or("Jellyfin не вернул список элементов.")?;
        let tracks: Vec<Track> = items.iter().filter_map(|item| {
            let id = item.get("Id")?.as_str()?.trim();
            let title = item.get("Name")?.as_str()?.trim();
            if !Self::valid_item_id(id) || title.is_empty() { return None; }
            let artist = item.get("AlbumArtist").and_then(Value::as_str)
                .or_else(|| item.get("Artists").and_then(Value::as_array).and_then(|a| a.first()).and_then(Value::as_str))
                .unwrap_or("").trim().to_owned();
            let album = item.get("Album").and_then(Value::as_str).unwrap_or("").trim().to_owned();
            let duration = item.get("RunTimeTicks").and_then(Value::as_f64).unwrap_or(0.0) / 10_000_000.0;
            Some(Track { id: id.to_owned(), title: title.to_owned(), artist, album, duration })
        }).collect();
        Ok(tracks)
    }

    pub async fn albums(&self) -> Result<Vec<Value>, String> {
        let user_id = self.require_user_id()?.to_owned();
        let mut url = self.endpoint("/Items")?;
        url.query_pairs_mut()
            .append_pair("IncludeItemTypes", "MusicAlbum")
            .append_pair("Recursive", "true")
            .append_pair("UserId", &user_id)
            .append_pair("Limit", "200")
            .append_pair("Fields", "ChildCount,AlbumArtist,PrimaryImageTag,ProductionYear");
        let data = self.auth_json(self.http.get(url)).await?;
        let items = data.get("Items").and_then(Value::as_array)
            .ok_or("Jellyfin не вернул список альбомов.")?;
        Ok(items.iter().filter_map(|item| {
            let id = item.get("Id")?.as_str()?;
            if !Self::valid_item_id(id) { return None; }
            Some(json!({
                "ID": id,
                "Title": item.get("Name").and_then(Value::as_str).unwrap_or("Альбом"),
                "Author": item.get("AlbumArtist").and_then(Value::as_str)
                    .or_else(|| item.get("Artists").and_then(Value::as_array).and_then(|a| a.first()).and_then(Value::as_str)).unwrap_or(""),
                "Count": item.get("ChildCount").and_then(Value::as_u64).unwrap_or(0),
                "Year": item.get("ProductionYear").and_then(Value::as_u64).unwrap_or(0),
                "source": "jellyfin"
            }))
        }).collect())
    }

    pub async fn album_tracks(&self, album_id: &str) -> Result<Vec<Track>, String> {
        if !Self::valid_item_id(album_id) { return Err("Некорректный ID альбома Jellyfin.".into()); }
        let user_id = self.require_user_id()?.to_owned();
        let mut url = self.endpoint("/Items")?;
        url.query_pairs_mut()
            .append_pair("ParentId", album_id)
            .append_pair("UserId", &user_id)
            .append_pair("IncludeItemTypes", "Audio")
            .append_pair("Recursive", "true")
            .append_pair("SortBy", "ParentIndexNumber,IndexNumber,SortName")
            .append_pair("SortOrder", "Ascending")
            .append_pair("Fields", "RunTimeTicks,Artists,Album,AlbumArtist");
        let data = self.auth_json(self.http.get(url)).await?;
        Self::parse_tracks(&data)
    }

    pub async fn search(&self, query: &str) -> Result<Value, String> {
        let term = query.trim();
        if term.is_empty() { return Err("Введите запрос для поиска в Jellyfin.".into()); }
        if term.len() > 200 { return Err("Запрос поиска слишком длинный.".into()); }
        let user_id = self.require_user_id()?.to_owned();
        let mut url = self.endpoint("/Search/Hints")?;
        url.query_pairs_mut()
            .append_pair("SearchTerm", term)
            .append_pair("IncludeItemTypes", "Audio,MusicAlbum,MusicArtist")
            .append_pair("Limit", "50")
            .append_pair("UserId", &user_id);
        let data = self.auth_json(self.http.get(url)).await?;
        let hints = data.get("SearchHints").and_then(Value::as_array)
            .ok_or("Jellyfin не вернул результаты поиска.")?;
        let mut tracks = Vec::new();
        let mut albums = Vec::new();
        let mut artists = Vec::new();
        for item in hints {
            let id = item.get("ItemId").and_then(Value::as_str).unwrap_or("");
            if !Self::valid_item_id(id) { continue; }
            let name = item.get("Name").and_then(Value::as_str).unwrap_or("");
            let kind = item.get("Type").and_then(Value::as_str).unwrap_or("");
            let value = json!({
                "ID": id,
                "Title": name,
                "Author": item.get("AlbumArtist").and_then(Value::as_str).unwrap_or(""),
                "Album": item.get("Album").and_then(Value::as_str).unwrap_or(""),
                "Type": kind,
                "Duration": item.get("RunTimeTicks").and_then(Value::as_f64).unwrap_or(0.0) / 10_000_000.0,
                "source": "jellyfin"
            });
            match kind {
                "Audio" => tracks.push(value),
                "MusicAlbum" => albums.push(value),
                "MusicArtist" => artists.push(value),
                _ => {}
            }
        }
        Ok(json!({"items": hints, "tracks": tracks, "albums": albums, "artists": artists}))
    }

    pub async fn playlists(&self) -> Result<Vec<Value>, String> {
        let user_id = self.require_user_id()?.to_owned();
        let mut url = self.endpoint("/Playlists")?;
        url.query_pairs_mut().append_pair("UserId", &user_id)
            .append_pair("Fields", "ChildCount,PrimaryImageAspectRatio");
        let data = self.auth_json(self.http.get(url)).await?;
        let items = data.get("Items").and_then(Value::as_array)
            .ok_or("Jellyfin не вернул список плейлистов.")?;
        Ok(items.iter().filter_map(|item| {
            let id = item.get("Id")?.as_str()?;
            if !Self::valid_item_id(id) { return None; }
            Some(json!({
                "ID": id,
                "Title": item.get("Name").and_then(Value::as_str).unwrap_or("Плейлист"),
                "Author": item.get("Owner").and_then(Value::as_str).unwrap_or(""),
                "Count": item.get("ChildCount").and_then(Value::as_u64).unwrap_or(0),
                "source": "jellyfin"
            }))
        }).collect())
    }

    pub async fn playlist_tracks(&self, playlist_id: &str) -> Result<Vec<Track>, String> {
        if !Self::valid_item_id(playlist_id) { return Err("Некорректный ID плейлиста Jellyfin.".into()); }
        let user_id = self.require_user_id()?.to_owned();
        let mut url = self.endpoint(&format!("/Playlists/{playlist_id}/Items"))?;
        url.query_pairs_mut().append_pair("UserId", &user_id)
            .append_pair("Fields", "RunTimeTicks,Artists,Album,AlbumArtist");
        let data = self.auth_json(self.http.get(url)).await?;
        Self::parse_tracks(&data)
    }

    pub async fn random_tracks(&self) -> Result<Vec<Track>, String> {
        let url = self.endpoint("/Items")?;
        let response = self.http.get(url)
            .query(&[
                ("IncludeItemTypes", "Audio"),
                ("Recursive", "true"),
                ("Limit", "50"),
                ("SortBy", "Random"),
                ("Fields", "RunTimeTicks,Artists,Album,AlbumArtist"),
            ])
            .header(AUTHORIZATION, self.authorization()?)
            .header("Accept", "application/json")
            .send().await.map_err(|_| "Не удалось получить аудиомедиатеку Jellyfin.".to_owned())?;
        if !response.status().is_success() {
            return Err(format!("Jellyfin вернул HTTP {} при загрузке медиатеки.", response.status().as_u16()));
        }
        let data: Value = response.json().await
            .map_err(|_| "Jellyfin вернул некорректный список аудиотреков.".to_owned())?;
        let items = data.get("Items").and_then(Value::as_array).ok_or("Jellyfin не вернул список аудиотреков.")?;
        let tracks: Vec<Track> = items.iter().filter_map(|item| {
            let id = item.get("Id")?.as_str()?.trim();
            let title = item.get("Name")?.as_str()?.trim();
            if id.is_empty() || title.is_empty() || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
                return None;
            }
            let artist = item.get("AlbumArtist").and_then(Value::as_str)
                .or_else(|| item.get("Artists").and_then(Value::as_array).and_then(|a| a.first()).and_then(Value::as_str))
                .unwrap_or("").trim().to_owned();
            let album = item.get("Album").and_then(Value::as_str).unwrap_or("").trim().to_owned();
            let duration = item.get("RunTimeTicks").and_then(Value::as_f64).unwrap_or(0.0) / 10_000_000.0;
            Some(Track { id: id.to_owned(), title: title.to_owned(), artist, album, duration })
        }).collect();
        if tracks.is_empty() { return Err("В медиатеке Jellyfin не найдены аудиотреки.".into()); }
        Ok(tracks)
    }

    pub async fn audio(&self, track: &Track) -> Result<Vec<u8>, String> {
        let url = self.endpoint(&format!(
            "/Audio/{}/stream.mp3?audioCodec=mp3",
            track.id
        ))?;
        let response = self.http.get(url)
            .header(AUTHORIZATION, self.authorization()?)
            .header("Accept", "audio/mpeg")
            .send().await.map_err(|_| "Не удалось загрузить аудиопоток Jellyfin.".to_owned())?;
        if !response.status().is_success() {
            return Err(format!("Jellyfin вернул HTTP {} при загрузке аудиопотока.", response.status().as_u16()));
        }
        let bytes = response.bytes().await.map_err(|_| "Не удалось прочитать аудиопоток Jellyfin.".to_owned())?;
        if bytes.is_empty() || bytes.len() > 128 * 1024 * 1024 {
            return Err("Аудиопоток пуст или превышает допустимый размер.".into());
        }
        Ok(bytes.to_vec())
    }
}

pub fn decode_mp3(bytes: Vec<u8>) -> Result<Vec<i16>, String> {
    let source = MediaSourceStream::new(Box::new(Cursor::new(bytes)), Default::default());
    let mut hint = Hint::new();
    hint.with_extension("mp3");
    let probed = get_probe().format(&hint, source, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|_| "Не удалось распознать аудиоформат Jellyfin.".to_owned())?;
    let mut format = probed.format;
    let track = format.default_track().ok_or("В аудиопотоке Jellyfin нет дорожки.")?;
    let track_id = track.id;
    let mut decoder = get_codecs().make(&track.codec_params, &DecoderOptions::default())
        .map_err(|_| "Не удалось создать декодер MP3.".to_owned())?;
    let mut stereo = Vec::<i16>::new();
    let mut sample_rate = 0u32;
    loop {
        let packet = match format.next_packet() {
            Ok(packet) => packet,
            Err(SymphoniaError::IoError(_)) => break,
            Err(SymphoniaError::ResetRequired) => return Err("Формат аудиопотока неожиданно изменился.".into()),
            Err(_) => break,
        };
        if packet.track_id() != track_id { continue; }
        let decoded = match decoder.decode(&packet) {
            Ok(decoded) => decoded,
            Err(SymphoniaError::DecodeError(_)) => continue,
            Err(_) => break,
        };
        sample_rate = decoded.spec().rate;
        let channels = decoded.spec().channels.count().max(1);
        let mut samples = SampleBuffer::<i16>::new(decoded.capacity() as u64, *decoded.spec());
        samples.copy_interleaved_ref(decoded);
        for frame in samples.samples().chunks(channels) {
            let left = frame.first().copied().unwrap_or(0);
            let right = frame.get(1).copied().unwrap_or(left);
            stereo.push(left);
            stereo.push(right);
        }
    }
    if stereo.is_empty() || sample_rate == 0 { return Err("Декодер не получил аудиоданные.".into()); }
    Ok(resample_stereo(&stereo, sample_rate, 48_000))
}

fn resample_stereo(input: &[i16], source_rate: u32, target_rate: u32) -> Vec<i16> {
    if source_rate == target_rate { return input.to_vec(); }
    let frames = input.len() / 2;
    if frames < 2 { return input.to_vec(); }
    let output_frames = (frames as u64 * target_rate as u64 / source_rate as u64) as usize;
    let mut output = Vec::with_capacity(output_frames * 2);
    for out_frame in 0..output_frames {
        let source_pos = out_frame as f64 * source_rate as f64 / target_rate as f64;
        let base = (source_pos.floor() as usize).min(frames - 2);
        let frac = (source_pos - base as f64).clamp(0.0, 1.0);
        for channel in 0..2 {
            let a = input[base * 2 + channel] as f64;
            let b = input[(base + 1) * 2 + channel] as f64;
            output.push((a + (b - a) * frac).round().clamp(i16::MIN as f64, i16::MAX as f64) as i16);
        }
    }
    output
}
