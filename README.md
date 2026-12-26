<p align="center">
  <img src="https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer/Server/Mediaflow/mediaflow.png" width="360" alt="Mediaflow">
</p>

# Mediaflow Optimizer for Jellyfin

A standalone, read-only video library analyzer. Review local files, audio tracks, subtitles, HDR, movie folders, disc structures and local trailers. The dashboard and recommendations are in Russian. Mediaflow for Jellyfin is optional.

[Установка](#установка) · [Installation](#installation) · [Releases](https://github.com/ionnim/Mediaflow/releases?q=jellyfin-optimizer-v)

## Установка

1. Проверьте версию сервера на панели Jellyfin. Откройте **Плагины → Репозитории → +**. Добавьте **Mediaflow Optimizer** с одним адресом из таблицы. Существующий репозиторий Mediaflow можно оставить.
2. Откройте **Плагины → Каталог → Mediaflow Optimizer**, установите плагин и перезапустите сервер в удобное время.
3. Откройте **Плагины → Мои плагины → Mediaflow Optimizer**. Выберите видеотеки и коды предпочитаемых языков. Сохраните выбор и нажмите **Проверить**. Для начала рекомендуем одну библиотеку.
4. Обновления скачивает штатная задача **Обновить плагины**. Новая версия загрузится после перезапуска Jellyfin.

| Версия Jellyfin | Адрес репозитория |
|---|---|
| 12.4.0 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer-repository/manifest.json` |
| 10.11.11 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer-repository/manifest-10.11.json` |

### Что проверяется

Плагин работает с фильмами, эпизодами и локальными трейлерами фильмов, которые Jellyfin уже проиндексировал в выбранных библиотеках. Он читает локальные источники в подключённых папках, пропускает символические ссылки и удалённые URL. Можно подключить медиатеку только для чтения. Для потоков нужен доступный процессу Jellyfin **ffprobe**. При его отсутствии сохраняются доступные сведения Jellyfin. Файлы ISO, DVD и Blu-ray отмечаются для ручного разбора без монтирования или чтения программ диска.

Проверка по букве и имени папки показывает возможный вариант оформления фильма. Оценка HEVC показывает разницу для заданного целевого битрейта. Реальное качество, скорость обработки и прямое воспроизведение требуют отдельных измерений. Для трейлеров учитываются профиль карусели и ограничения Top Shelf. Неизвестные языки, оригинал, доступность и особые форматы звука требуют проверки человеком.

### Данные и права

По умолчанию ничего не выбрано. Для проверки требуется пользовательская сессия администратора. У каждого администратора свой выбор библиотек, список скрытых рекомендаций и отчёт. Одновременно выполняется одна проверка. Между файлами она ждёт окончания активного воспроизведения. Остановка проверки оставляет предыдущий отчёт. Повторный запуск использует кэш неизменённых файлов. В истории сохраняются сводки до 20 завершённых проверок, отчёт с файлами доступен для последней проверки текущего набора библиотек и параметров.

В каталоге данных Jellyfin в `mediaflow-optimizer/<SystemId>/optimizer.db` хранятся настройки, технические результаты, названия, имена файлов и решения. Для резервного копирования используйте SQLite backup или остановите сервер перед копированием. В API нет операций перезаписи, удаления, переименования или перекодирования медиа. Скрытие рекомендации действует только на список. Приложение Mediaflow с поддержкой Optimizer использует те же данные в настройках администрирования выбранного сервера.

## Installation

In Jellyfin, open **Plugins → Repositories**, add **Mediaflow Optimizer** with the matching URL above, then install it from **Catalog**. Restart Jellyfin, open the plugin page as an administrator, choose libraries, save and start a scan. The server and app use the same administrator-specific reports. No library is selected by default. Keep the existing Mediaflow repository if installed. Jellyfin's **Update Plugins** task downloads future releases. Restart Jellyfin to activate a new version.

## Build and verification

The [release workflow](.github/workflows/jellyfin-optimizer-release.yml) pins both self-contained Linux server distributions. Use .NET SDKs 9 and 10, Python 3.10+, FFmpeg and ffprobe. Pass the directories containing the matching Jellyfin binaries to `python3 -B Server/Optimizer/tools/build.py --jellyfin10 <dir> --jellyfin12 <dir>`, then run `python3 -B Server/Optimizer/release/catalog.py`. The workflow runs analysis tests and installs each package through a disposable catalog with synthetic media. It also checks access control, repeated scans, persistence after restart, coexistence with Mediaflow, and unchanged media hashes and modification times.

Public packages include the plugin assembly, metadata, artwork and [license](LICENSE). FFmpeg is provided by the host. Jellyfin 10.11.11 and 12.4.0 use separate feeds and binaries. Replace the feed when switching server lines.
