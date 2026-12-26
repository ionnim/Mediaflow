<p align="center">
  <img src="https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer/Server/Mediaflow/mediaflow.png" width="360" alt="Mediaflow">
</p>

# Mediaflow Optimizer for Jellyfin

A standalone, read-only video library analyzer. Review local files, audio tracks, subtitles, HDR, movie folders, disc structures and local trailers. The dashboard and recommendations are in Russian. Mediaflow for Jellyfin is optional.

[Установка](#установка) · [Installation](#installation) · [Releases](https://github.com/ionnim/Mediaflow/releases?q=jellyfin-optimizer-v)

## Установка

1. Проверьте версию сервера на панели Jellyfin. Откройте **Плагины → Репозитории → +**. Добавьте **Mediaflow Optimizer** с одним адресом из таблицы. Существующий репозиторий Mediaflow можно оставить.
2. Откройте **Плагины → Каталог → Mediaflow Optimizer**, установите плагин и перезапустите сервер в удобное время.
3. Откройте **Плагины → Мои плагины → Mediaflow Optimizer**. Выберите медиатеку или отдельные папки и укажите коды предпочитаемых языков. Для первого запуска выберите **Первые 10** и нажмите **Сохранить и проверить**. Если настройки уже сохранены, нажмите **Проверить**.
4. Обновления скачивает штатная задача **Обновить плагины**. Новая версия загрузится после перезапуска Jellyfin.

| Версия Jellyfin | Адрес репозитория |
|---|---|
| 12.4.0 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer-repository/manifest.json` |
| 10.11.11 | `https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-optimizer-repository/manifest-10.11.json` |

### Как проверить часть медиатеки

1. Нажмите **Выбрать папки** рядом с медиатекой. Галочка включает папку вместе со всеми вложенными папками. Кнопка **Открыть** позволяет перейти на уровень ниже. Поиск по части названия действует на текущем уровне. Для возврата ко всей медиатеке нажмите **Все папки**.
2. Укажите объём проверки. **Всё** охватывает все отмеченные папки. **Первые 10** ограничивает проверку первыми десятью видео во всём выборе. В режиме **Диапазон** начальный номер 11 и количество 5 означают видео с 11-го по 15-е, а количество 0 означает до конца списка. Можно выбрать до 64 непересекающихся папок.
3. **Сохранить** только запоминает выбор. **Сохранить и проверить** сразу начинает анализ. На первом этапе Optimizer читает индекс Jellyfin для подсчёта подходящих видео. Затем он проверяет потоки только для выбранного диапазона. Медиатеки упорядочены по идентификатору, внутри каждой используется сортировочное название и идентификатор. При изменениях индекса порядок может поменяться. Каждый эпизод считается отдельно. Дополнительные версии и трейлеры учитываются в счётчике файлов.
4. На странице видны этап, текущая медиатека и название, число видео, время с начала проверки, результаты из кэша и пропуски. Во время воспроизведения проверка приостанавливается автоматически. Страницу можно закрыть и открыть повторно. Вкладки **Рекомендации**, **Файлы** и **История** показывают завершённые проверки для сохранённого выбора. Частичная проверка не заменяет отчёт всей медиатеки. Чтобы открыть прежний отчёт, верните его настройки и нажмите **Сохранить**.

### Продолжение во время просмотра

Во время автоматической паузы администратор, запустивший проверку, может нажать **Продолжить сейчас** в настройках плагина или в приложении Mediaflow. Если вы обновили плагин в открытой вкладке, заново откройте его параметры через «Мои плагины».

До конца этой проверки Optimizer делает паузы по 250 мс при чтении страниц индекса и по 750 мс при проверке файлов. Он запускает один процесс ffprobe за раз и по возможности снижает его приоритет. Жёсткого ограничения нагрузки на диск и процессор нет. Если воспроизведение замедлится, проверку можно остановить. При следующем запуске автоматическая пауза снова действует.

### Что проверяется

Плагин работает с фильмами, эпизодами, обычными видео и локальными трейлерами фильмов, которые Jellyfin уже проиндексировал в выбранных библиотеках. Он читает локальные источники в подключённых папках, пропускает символические ссылки и удалённые URL. Можно подключить медиатеку только для чтения. Для потоков нужен доступный процессу Jellyfin **ffprobe**. При его отсутствии сохраняются доступные сведения Jellyfin. Файлы ISO, DVD и Blu-ray отмечаются для ручного разбора без монтирования или чтения программ диска.

Проверка по букве и имени папки показывает возможный вариант оформления фильма. Оценка HEVC показывает разницу для заданного целевого битрейта. Реальное качество, скорость обработки и прямое воспроизведение требуют отдельных измерений. Для трейлеров учитываются профиль карусели и ограничения Top Shelf. Неизвестные языки, оригинал, доступность и особые форматы звука требуют проверки человеком.

### Данные и права

По умолчанию ничего не выбрано. Для проверки требуется пользовательская сессия администратора. У каждого администратора свой выбор библиотек, список скрытых рекомендаций и отчёт. Одновременно выполняется одна проверка. По умолчанию между файлами она ждёт окончания активного воспроизведения. Остановка проверки оставляет предыдущий отчёт. Повторный запуск использует кэш неизменённых файлов. В истории каждого администратора хранится до 20 завершённых проверок. В пределах этой истории для каждого набора медиатек, папок, диапазона и языков доступен последний подробный отчёт.

В каталоге данных Jellyfin в `mediaflow-optimizer/<SystemId>/optimizer.db` хранятся настройки, технические результаты, названия, относительные имена папок, имена файлов и решения. Для резервного копирования используйте SQLite backup или остановите сервер перед копированием. В API нет операций перезаписи, удаления, переименования или перекодирования медиа. Скрытие рекомендации действует только на список. Приложение Mediaflow с поддержкой Optimizer использует те же данные в настройках администрирования выбранного сервера.

## Installation

In Jellyfin, open **Plugins → Repositories**, add **Mediaflow Optimizer** with the matching URL above, then install it from **Catalog**. Restart Jellyfin, open the plugin page as an administrator, select libraries or subfolders, then save and scan in one step. Try the first ten titles or a custom range before a full scan. The server and app use the same administrator-specific reports. No library is selected by default. Keep the existing Mediaflow repository if installed. Jellyfin's **Update Plugins** task downloads future releases. Restart Jellyfin to activate a new version.

## Build and verification

The [release workflow](.github/workflows/jellyfin-optimizer-release.yml) pins both self-contained Linux server distributions. Use .NET SDKs 9 and 10, Python 3.10+, FFmpeg and ffprobe. Pass the directories containing the matching Jellyfin binaries to `python3 -B Server/Optimizer/tools/build.py --jellyfin10 <dir> --jellyfin12 <dir>`, then run `python3 -B Server/Optimizer/release/catalog.py`. The workflow runs analysis tests and installs each package through a disposable catalog with synthetic media. It also checks access control, repeated scans, persistence after restart, coexistence with Mediaflow, and unchanged media hashes and modification times.

Public packages include the plugin assembly, metadata, artwork and [license](LICENSE). FFmpeg is provided by the host. Jellyfin 10.11.11 and 12.4.0 use separate feeds and binaries. Replace the feed when switching server lines.
