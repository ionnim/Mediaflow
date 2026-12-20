<p align="center">
  <img src="https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-plugin/Server/Mediaflow/mediaflow.png" width="420" alt="Mediaflow">
</p>

# Mediaflow for Jellyfin

The server plugin for the Mediaflow app on iPhone, iPad, Apple TV and Mac. It collects playback statistics across Jellyfin clients and provides year recaps, ratings, reviews, invitations, Kinopoisk imports and library search. Optional integrations include Seerr, a model mirror and the Harrier worker.

[Installation](#installation) · [Инструкция на русском](#установка) · [Releases](https://github.com/ionnim/Mediaflow/releases) · [Source code](https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin/Server/Mediaflow)

The plugin maintains a seven-day ETV guide for all viewers on the server. Restricted titles keep their time slots and are hidden from viewers without access. Playback starts on demand in Mediaflow.

Starting with 0.6.15.0, the optional Seerr queue submits confirmed movies and seasons as the viewer’s quota becomes available. With a compatible app and plugin 0.6.16.0 or later, enter the Seerr URL and API key under **Plugins → My Plugins → Mediaflow**. [Seerr setup](Server/docs/SeerrQueue.md)

## Installation

1. In the Jellyfin dashboard, check your server version. Open **Plugins → Repositories → +**. Enter **Mediaflow** and copy the matching URL below. Use one feed per server.
2. Save, open **Plugins → Catalog**, select **Mediaflow** and install the latest version. Restart Jellyfin. Check the version and logo under **My Plugins**.
3. For an existing manual installation up to 0.6.11.0, use the same steps once. Keep the existing plugin installed and back up your Jellyfin data before the transition. Future releases use Jellyfin’s **Update Plugins** scheduled task. Restart Jellyfin after an update to load it.

| Jellyfin server | Repository URL |
| --- | --- |
| 12.4.0 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-repository/manifest.json` |
| 10.11.11 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-repository/manifest-10.11.json` |

The feeds target different .NET versions. If you move between these server versions, replace the repository URL and select the appropriate package. Each release includes the plugin, its managed dependency, notices and artwork. Existing external workers and downloaded models live outside the plugin directory. The server stores playback activity in its data directory. Access to library items follows the viewer’s Jellyfin permissions.

## Установка

Плагин хранит общую программу ETV на семь дней. Зрители без доступа к фильму видят только время передачи. Воспроизведение начинается при открытии канала в Mediaflow.

С версии 0.6.15.0 можно включить [личную очередь Seerr](Server/docs/SeerrQueue.md). Плагин отправляет подтверждённые заявки по мере освобождения лимита. Для этого нужно приложение с поддержкой очереди. Начиная с 0.6.16.0 адрес и API-ключ Seerr можно указать в **Плагины → Мои плагины → Mediaflow**.

1. Проверьте версию сервера на панели управления Jellyfin. Откройте **Плагины → Репозитории → +**. Укажите имя **Mediaflow** и скопируйте одну ссылку для своей версии из таблицы выше.
2. Сохраните репозиторий. Откройте **Плагины → Каталог → Mediaflow**, установите последнюю версию и перезапустите Jellyfin. Проверьте номер версии и логотип в разделе **Мои плагины**.
3. Если вы ставили 0.6.11.0 или более раннюю версию вручную, сделайте резервную копию данных Jellyfin и один раз установите новую версию из каталога поверх прежней. Дальше обновления скачивает штатная задача Jellyfin **Обновить плагины**. После обновления перезапустите сервер.

Для перехода между версиями Jellyfin из таблицы смените адрес репозитория и установите подходящий пакет. Плагин хранит историю воспроизведения в каталоге данных сервера и проверяет права зрителя при доступе к медиатеке. Настроенный обработчик Harrier и скачанные модели хранятся отдельно.

## Building from source

On Linux x64, install .NET SDKs 9.0.100 and 10.0.100, FFmpeg, Python 3.10+, curl and unzip. Run `bash Server/release/build-linux.sh` from the plugin branch. It checks the Jellyfin distributions against pinned SHA-256 values, builds both packages and tests installation through a temporary Jellyfin catalog.

GitHub Actions publishes versioned ZIPs, the logo, two manifests and SHA256SUMS at `jellyfin-vX.Y.Z.W`. Jellyfin uses the checksum in the matching manifest. The repository URLs advance together after the public downloads have been checked. The project license and third-party notices are included in the archives.
