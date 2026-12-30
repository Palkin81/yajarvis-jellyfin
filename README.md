# YaJarvis — Jellyfin

Rust-плагин для YaJarvis: радио из случайных аудиотреков медиатеки Jellyfin с автоматическим пополнением очереди.

## Этап 1

- Проверка подключения: `GET /System/Info`.
- API-ключ передаётся только в заголовке `Authorization: MediaBrowser Token="…"`.
- Воспроизведение MP3 декодируется в PCM 48 кГц stereo и передаётся через штатный интерфейс YaJarvis `music.pcm`.
- Музыкальные операции: `play`, `pause`, `resume`, `stop`, `next`, `volume`, `state` и `snapshot`.
- Голосовые фразы: «включи джеллифин» и «включи радио из медиатеки».

## Настройки

- **Адрес Jellyfin** — URL с протоколом `http://` или `https://`, доменом или IP-адресом.
- **API-ключ Jellyfin** — ключ API в поле типа `password`.

Ключ передаётся только в HTTP-заголовке. Он не добавляется к URL, не выводится в логи и не включается в тексты ошибок. Для Rust-плагина `network_allow` не используется.

## Сборка

Нужны Rust stable, `rustup`, Zig и `zip`.

```sh
cargo build --release --target x86_64-unknown-linux-gnu -p plugin
rustup target add aarch64-unknown-linux-musl
cargo install cargo-zigbuild --locked
cargo zigbuild --release --target aarch64-unknown-linux-musl -p plugin
```

Или запустите `sh build.sh`: скрипт собирает обе архитектуры и формирует `dist/jarvis-plugin-arm64.zip`.

GitHub Actions проверяет сборки x86_64 и aarch64 при push в `rust-port` и при открытии PR в `main`. Release workflow не запускается от push/PR и требует отдельного тега `v*`; для этой ветки теги и релизы не создаются.

## Не входит в этап 1

Quick Connect, логин и пароль, плейлисты, поиск, альбомы и прочие операции каталога Jellyfin.
