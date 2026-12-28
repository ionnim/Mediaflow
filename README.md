<p align="center">
  <img src="https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-plugin/Server/Mediaflow/mediaflow.png" width="420" alt="Mediaflow">
</p>

# Mediaflow for Jellyfin

The server plugin for the Mediaflow app on iPhone, iPad, Apple TV and Mac. It collects playback statistics across Jellyfin clients and provides year recaps, ratings, reviews, invitations, Kinopoisk imports and library search. Optional integrations include Seerr, a model mirror and the Harrier worker.

[Installation](#installation) · [Инструкция на русском](#установка) · [Releases](https://github.com/ionnim/Mediaflow/releases) · [Source code](https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin/Server/Mediaflow)

The plugin maintains a seven-day ETV guide for all viewers on the server. Restricted titles keep their time slots and are hidden from viewers without access. Playback starts on demand in Mediaflow.

Starting with 0.6.15.0, the optional Seerr queue submits confirmed movies and seasons as the viewer’s quota becomes available. With a compatible app and plugin 0.6.16.0 or later, enter the Seerr URL and API key under **Plugins → My Plugins → Mediaflow**. [Seerr setup](Server/docs/SeerrQueue.md)

## Spotlight library

Clients can request separate title and person changes with `separatePeople=true` on the Spotlight endpoint. The same revision covers movies, series, Jellyfin BoxSets and people with acting or directing credits. A person with both roles has a single portrait and destination. The server stores compressed metadata and the last sync baseline per viewer in SQLite. It checks visibility before reusing data and verifies a current credit on the fast path for opening a person. Earlier clients continue to receive schema 1.

## Actor names in Spotlight

With Seerr configured, Mediaflow fills in missing Russian or Latin spellings for actors in the viewer’s Spotlight index. Disable this in **Mediaflow → Seerr**. Only a public person ID and language are sent to Seerr with the service credentials. Jellyfin metadata, profile details and library titles stay local.

The plugin prefers TMDB names and aliases. For missing Russian names it checks an offline [Wikidata](https://www.wikidata.org/wiki/Wikidata:Licensing) directory (CC0) against both TMDB and IMDb IDs and available birth dates. A different TMDB ID requires a unique IMDb match, matching dates and an acting credit in the current library. Only the spelling can change. The bundled directory ships with the plugin and can be refreshed in later releases with `Server/tools/build_spotlight_wikidata.py`.

The first index request starts background work. Later refreshes include newly translated credits. The server shares a SQLite cache between devices, rechecking names after 30 days and missing translations after 7 days. Temporary failures do not replace a cached name. Old TMDB entries expire after 90 days. The local Wikidata cache is rebuilt when the plugin changes. No separate TMDB or Wikidata key is required.

## Semantic search on Windows x64

After updating the plugin and restarting Jellyfin, open **Plugins → My Plugins → Mediaflow → Search** as an administrator. Select **Update Harrier** or **Install Harrier**. Jellyfin downloads Microsoft Harrier 0.6B F16 (1.2 GB) from [Hugging Face](https://huggingface.co/mradermacher/harrier-oss-v1-0.6b-GGUF/tree/d79decec1ab9442e969e79804515b9c31683d30e) if needed. Allow at least 1.5 GB free on the Jellyfin data drive. The CPU and Vulkan worker is included and requires Visual C++ x64. No PowerShell or Python is required.

You can close the page. A failed or cancelled download leaves 270M in use. After verifying the file and testing the worker, Jellyfin switches to 0.6B and rebuilds the index in the background. Search is ready when the page shows **Ready**. Model files live in the server data directory outside the device quota. An explicit service model path takes precedence and disables the download button.

**Index acceleration.** Leave **Automatic** enabled to prefer a discrete GPU. Vulkan ships with the plugin. For NVIDIA, **Install CUDA** downloads 661 MB from [llama.cpp b12939](https://github.com/ggml-org/llama.cpp/releases/tag/b12939). Allow 1.4 GB free during installation, 780 MB afterwards. Check your [NVIDIA driver](https://docs.nvidia.com/deploy/cuda-compatibility/) and [CUDA terms](https://docs.nvidia.com/cuda/eula/index.html). Harrier tries installed CUDA first, then Vulkan, then CPU. **Prefer GPU** also permits integrated graphics. **CPU only** skips GPU setup. CPU threads default to half the logical processors, capped at eight.

The worker stays loaded until its queue empties. Changes apply at batch boundaries. **Test acceleration** processes a single sample without changing the index. Check the last device and API shown there. During indexing the dashboard shows films per minute, an estimate of time left, worker CPU usage and the busiest Windows GPU engine for that process when available.

After a complete, nonempty 0.6B index, Mediaflow removes only checksum-verified Harrier 270M weights in its standard locations. The service may lack permission for Program Files. Explicit model paths and backups are preserved.

## Models for devices

Open **Plugins → My Plugins → Mediaflow → Models**. Enable sharing, save the storage limit and choose which files to download. All four models take 7.28 GB. New installations default to an 8 GB limit. Upgrades keep your previous limit. Jellyfin verifies each file from Hugging Face before serving it to Mediaflow. Recommendations run on the device. Harrier runs separately on your server for semantic search.

## Live map

Starting with 0.6.22.0, an unconfigured server automatically downloads [DB-IP City Lite](https://db-ip.com/db/download/ip-to-city-lite). No account is needed. The plugin checks daily for new monthly editions over HTTPS at db-ip.com and download.db-ip.com. A failed update leaves the last working file in use. DB-IP supplies approximate coordinates without an accuracy radius. IP Geolocation by [DB-IP](https://db-ip.com/) under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Coordinates are rounded for display.

Under **Plugins → My Plugins → Mediaflow → Map · GeoIP**, choose DB-IP, [MaxMind GeoLite2 City](https://dev.maxmind.com/geoip/geolite2-free-geolocation-data/) with your own account ID and license key, a local .mmdb file (up to 192 MiB), or disable lookups. Use HTTPS. Existing settings are preserved. Deleting a database stops updates. Removing a saved key is a separate action.

Only administrators can see approximate areas and open the associated active sessions. Lookups run locally. From 0.6.23.0 the map retains the approximate start location in memory for the current playback, including pauses. A new play gets a new lookup. Local networks and unknown locations have no pins. With a reverse proxy, check [Jellyfin’s trusted proxies](https://jellyfin.org/docs/general/post-install/networking/reverse-proxy/). An existing MEDIAFLOW_GEOIP_FILE selects external read-only SQLite mode.

## Installation

1. In the Jellyfin dashboard, check your server version. Open **Plugins → Repositories → +**. Enter **Mediaflow** and copy the matching URL below. Use one feed per server.
2. Save, open **Plugins → Catalog**, select **Mediaflow** and install the latest version. Restart Jellyfin. Check the version and logo under **My Plugins**.
3. For an existing manual installation up to 0.6.11.0, use the same steps once. Keep the existing plugin installed and back up your Jellyfin data before the transition. Future releases use Jellyfin’s **Update Plugins** scheduled task. Restart Jellyfin after an update to load it.

| Jellyfin server | Repository URL |
| --- | --- |
| 12.4.0 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-repository/manifest.json` |
| 10.11.11 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-repository/manifest-10.11.json` |

The feeds target different .NET versions. If you move between these server versions, replace the repository URL and select the appropriate package. Each release includes the plugin, its managed dependencies, notices and artwork. Existing external workers and downloaded models live outside the plugin directory. The server stores playback activity in its data directory. Access to library items follows the viewer’s Jellyfin permissions.

### Windows updates

When upgrading from 0.6.19.0 or earlier, let **Update Plugins** finish, then restart the Windows service once while nobody is watching. If an earlier rollback disabled automatic updates, install the current version from **Catalog**. Check **My Plugins** after the restart.

Starting with 0.6.20.0, Mediaflow checks old Mediaflow installation folders once at startup. If Windows has kept an old DLL open, the old copy stays disabled until Jellyfin can remove it on a later restart. A temporary second folder is expected. Keep the active folder, plugin configuration and server data in place.

If a previous update already left a folder without `meta.json` and Jellyfin keeps loading an earlier version, stop the service and back up the plugin directories. Move only the verified obsolete Mediaflow folders outside `plugins`. Start the service and install the latest package from the catalog if needed. The protection takes effect when the new plugin first loads.

## Медиатека Spotlight

С параметром `separatePeople=true` плагин передаёт изменения персон отдельно от фильмов, сериалов и коллекций Jellyfin. Общая версия связывает обе части ответа. Человек с актёрскими и режиссёрскими работами получает одну карточку и одно фото. Сжатые данные и последняя версия индекса хранятся в SQLite для каждого профиля. Плагин сверяет права при восстановлении и проверяет доступность роли при быстром открытии персоны. Для прежних клиентов сохраняется первая версия протокола.

## Имена актёров в Spotlight

При настроенном Seerr плагин дополняет недостающие русские и латинские написания имён актёров из доступных зрителю фильмов и сериалов. Функцию можно выключить в разделе **Mediaflow → Seerr**. В Seerr передаются публичный номер персоны в TMDB и язык со служебным ключом. Список фильмов, профиль и данные просмотра остаются на сервере.

В приоритете имена и варианты из TMDB. Если русского имени нет, плагин сверяет локальный справочник [Wikidata](https://www.wikidata.org/wiki/Wikidata:Licensing) (CC0) по номерам TMDB, IMDb и доступным датам рождения. Для другого номера TMDB нужны однозначное совпадение IMDb, совпадение дат и подтверждённая роль в доступном фильме или сериале. Меняется только поисковое написание. Исходные данные Jellyfin сохраняются. Справочник входит в плагин и обновляется при подготовке новых версий с помощью `Server/tools/build_spotlight_wikidata.py`.

Первый запрос индекса запускает фоновую проверку. Новые имена поступают на устройства при последующих обновлениях Spotlight. Кэш SQLite общий для устройств. Плагин проверяет найденные имена через 30 дней, отсутствующие переводы через 7 дней. При временной ошибке предыдущая запись TMDB доступна до 90 дней. При обновлении плагина локальный кэш Wikidata создаётся заново. Отдельные ключи TMDB и Wikidata не нужны.

## Установка

Плагин хранит общую программу ETV на семь дней. Зрители без доступа к фильму видят только время передачи. Воспроизведение начинается при открытии канала в Mediaflow.

С версии 0.6.15.0 можно включить [личную очередь Seerr](Server/docs/SeerrQueue.md). Плагин отправляет подтверждённые заявки по мере освобождения лимита. Для этого нужно приложение с поддержкой очереди. Начиная с 0.6.16.0 адрес и API-ключ Seerr можно указать в **Плагины → Мои плагины → Mediaflow**.

1. Проверьте версию сервера на панели управления Jellyfin. Откройте **Плагины → Репозитории → +**. Укажите имя **Mediaflow** и скопируйте одну ссылку для своей версии из таблицы выше.
2. Сохраните репозиторий. Откройте **Плагины → Каталог → Mediaflow**, установите последнюю версию и перезапустите Jellyfin. Проверьте номер версии и логотип в разделе **Мои плагины**.
3. Если вы ставили 0.6.11.0 или более раннюю версию вручную, сделайте резервную копию данных Jellyfin и один раз установите новую версию из каталога поверх прежней. Дальше обновления скачивает штатная задача Jellyfin **Обновить плагины**. После обновления перезапустите сервер.

Для перехода между версиями Jellyfin из таблицы смените адрес репозитория и установите подходящий пакет. Плагин хранит историю воспроизведения в каталоге данных сервера и проверяет права зрителя при доступе к медиатеке. Настроенный обработчик Harrier и скачанные модели хранятся отдельно.

### Поиск по смыслу на Windows x64

После обновления плагина и перезапуска Jellyfin откройте от имени администратора **Плагины → Мои плагины → Mediaflow → Поиск**. Нажмите **Обновить Harrier** или **Установить Harrier**. Если модели ещё нет, Jellyfin скачает Microsoft Harrier 0.6B F16 (1,2 ГБ) с [Hugging Face](https://huggingface.co/mradermacher/harrier-oss-v1-0.6b-GGUF/tree/d79decec1ab9442e969e79804515b9c31683d30e). Оставьте на диске с данными Jellyfin хотя бы 1,5 ГБ. Обработчик входит в плагин и использует библиотеки Visual C++ x64. PowerShell и Python не требуются.

Страницу можно закрыть. При отмене или сбое загрузки продолжит работать 270M. После проверки файла и пробного поиска сервер переключится на 0.6B и пересчитает индекс в фоне. Дождитесь статуса **Готово**. Файлы модели хранятся в данных сервера отдельно от лимита моделей для устройств. Если у службы явно задан путь к модели, он имеет приоритет и кнопка загрузки скрыта.

**Ускорение индексации.** Оставьте «Автоматически», чтобы использовать дискретную видеокарту. Vulkan входит в плагин. Для NVIDIA кнопка «Установить CUDA» загружает 661 МБ из [выпуска llama.cpp b12939](https://github.com/ggml-org/llama.cpp/releases/tag/b12939). На время установки нужно 1,4 ГБ свободного места, затем библиотеки занимают 780 МБ. Проверьте [драйвер NVIDIA](https://docs.nvidia.com/deploy/cuda-compatibility/) и [условия CUDA](https://docs.nvidia.com/cuda/eula/index.html). Harrier сначала пробует установленную CUDA, затем Vulkan и при сбое переходит на процессор. Режим «Предпочитать видеокарту» разрешает также встроенную графику. «Только процессор» отключает ускорение на видеокарте. По умолчанию для CPU используется половина доступных логических процессоров, максимум восемь потоков.

Harrier держит модель в памяти до конца очереди. Изменения применяются со следующей группы фильмов. Когда очередь пуста, нажмите «Проверить ускорение». Плагин обработает один пример без изменения индекса и покажет, на каком устройстве он выполнился. Во время работы доступны скорость, оценка оставшегося времени, доля CPU и загрузка наиболее занятого блока GPU для процесса Harrier, если Windows отдаёт счётчики.

Когда у всех фильмов непустой библиотеки появятся векторы 0.6B, плагин удалит из штатных папок только файлы весов Harrier 270M с подтверждённой контрольной суммой. В Program Files у службы может не хватить прав. Явно заданные пути к модели и резервные копии сохраняются.

### Модели для устройств

Откройте **Плагины → Мои плагины → Mediaflow → Модели**. Включите раздачу, сохраните лимит места и выберите, какие файлы скачать. Все четыре модели занимают 7,28 ГБ. У новых установок лимит 8 ГБ, при обновлении сохраняется прежний лимит. Jellyfin проверяет каждый файл с Hugging Face перед раздачей. Подбор работает на устройстве. Серверный поиск по смыслу использует отдельную модель Harrier.

### Карта просмотров

С версии 0.6.22.0 при отсутствии настроенной базы плагин автоматически скачивает [DB-IP City Lite](https://db-ip.com/db/download/ip-to-city-lite) без аккаунта и ключа. Сервер ежедневно проверяет наличие нового ежемесячного выпуска по HTTPS через db-ip.com и download.db-ip.com. При ошибке обновления сохраняется рабочая база. [DB-IP](https://db-ip.com/) предоставляет примерные координаты без радиуса точности на условиях [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Координаты округляются для отображения.

В разделе **Плагины → Мои плагины → Mediaflow → Карта · GeoIP** можно выбрать DB-IP, [MaxMind GeoLite2 City](https://dev.maxmind.com/geoip/geolite2-free-geolocation-data/) со своим ID аккаунта и ключом, локальный файл .mmdb до 192 МиБ или отключить геолокацию. Используйте HTTPS. Существующие настройки сохраняются. Удаление файла отключает обновления. Сохранённый ключ удаляется отдельно.

В разделе «Сейчас смотрят» администратор видит примерный район подключения и может перейти к зрителям и сеансам. Адреса обрабатываются локально. С версии 0.6.23.0 в памяти остаётся примерное место начала текущего просмотра, в том числе на паузе. При новом запуске область определяется заново. Если все зрители отображаются как локальные, проверьте настройки [доверенных прокси Jellyfin](https://jellyfin.org/docs/general/post-install/networking/reverse-proxy/). При заданной MEDIAFLOW_GEOIP_FILE используется внешняя база SQLite только для чтения.

### Обновления в Windows

При переходе с версии 0.6.19.0 или старше дождитесь завершения задачи **Обновить плагины**. Когда на сервере нет активных просмотров, один раз перезапустите службу Windows. Если после прошлого отката автоматическое обновление отключилось, установите текущую версию через **Каталог**. После перезапуска проверьте номер в разделе **Мои плагины**.

Начиная с 0.6.20.0 Mediaflow один раз при запуске проверяет папки своих старых версий. Если Windows удерживает DLL, старая копия останется отключённой. После освобождения файлов Jellyfin удалит её при следующем запуске. Временную вторую папку можно оставить на месте. Сохраняйте папку действующей версии, конфигурацию плагинов и данные сервера.

Если после прежнего сбоя уже осталась папка без `meta.json` и Jellyfin продолжает запускать старую версию, остановите службу и сделайте резервную копию папок плагина. Перенесите за пределы `plugins` только проверенные устаревшие папки Mediaflow. Запустите службу и при необходимости установите последнюю версию через каталог. Защита начнёт работать при первом запуске новой версии.

## Building from source

On Linux x64, install .NET SDKs 9.0.100 and 10.0.100, FFmpeg, Python 3.10+, curl, xz-utils and unzip. The script downloads the pinned LLVM-MinGW toolchain, llama.cpp headers and CPU libraries, checks their SHA-256 digests and embeds the Windows helper with its licenses in each assembly. Run `bash Server/release/build-linux.sh` from the plugin branch. It checks the Jellyfin distributions against pinned SHA-256 values, builds both packages and tests installation through a temporary Jellyfin catalog.

Before publishing, GitHub Actions also runs a Windows Jellyfin 12.4 upgrade from 0.6.19.0 with the old DLLs held open across restarts. It checks automatic updates, configuration, the active version and cleanup after release of the file handles.

GitHub Actions publishes versioned ZIPs, the logo, two manifests and SHA256SUMS at `jellyfin-vX.Y.Z.W`. Jellyfin uses the checksum in the matching manifest. The repository URLs advance together after the public downloads have been checked. The project license and third-party notices are included in the archives.
