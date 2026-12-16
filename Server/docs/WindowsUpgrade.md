# Обновление Mediaflow на Jellyfin 12.4 под Windows

Для сборки **0.6.9.0 Harrier** используйте [инструкцию для серверного индекса](HarrierWindows.md). У неё отдельный архив с окончанием `-windows-harrier.zip` и параметр `-EnableServerIndex`. Команды ниже относятся к прежним пакетам.

## Mediaflow 0.6.9.0 и видимость отзывов

Обновление делает видимыми общие отзывы Mediaflow от авторов, скрытых на экране входа Jellyfin. Это касается и прежних публикаций. Доступ к библиотекам и ограничения импортированных отзывов Jellyfin Enhanced сохраняются. Повторный импорт и изменение видимости учётных записей не нужны.

Для Jellyfin 12.4.0 скопируйте ZIP в `J:\Jellyfin`. Выберите время для перезапуска службы и откройте PowerShell от имени администратора. Установщик сохраняет резервную копию. Сверьте каталоги сервера и резервных копий с вашей установкой.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0690-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.9.0-jellyfin-12.4-windows.zip' -DestinationPath $work -ErrorAction Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После сообщения `Installed Mediaflow 0.6.9.0` откройте «Рейтинги и отзывы» под вторым зрителем с доступом к тому же фильму. Сверьте общую запись на странице фильма и в ленте. В обновлённом приложении автор может удержать карточку для правки или удаления. Администратор может удалить чужую запись. Сервер отклонит действие, если отзыв успел измениться.

## Mediaflow 0.6.8.0 и быстрые «Итоги года»

Скопируйте ZIP в `J:\Jellyfin` и откройте PowerShell от имени администратора. Установщик сохранит резервную копию и перезапустит службу JellyfinServer. Повторный перенос истории не нужен.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0680-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.8.0-jellyfin-12.4-windows.zip' -DestinationPath $work -ErrorAction Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

Дождитесь строки `Installed Mediaflow 0.6.8.0`. Установленная версия приложения продолжит читать архив постранично. Обновлённое приложение получает показатели для слайдов вместе с годовой сводкой. Запросы Seerr и загрузка постеров идут отдельно.

## Mediaflow 0.6.7.0 и сопоставление через Seerr

В Windows-архиве `Mediaflow-0.6.7.0-jellyfin-12.4-windows.zip` установщик `Update-Mediaflow.ps1` находится в корне. Скопируйте ZIP в `J:\Jellyfin` и выполните команды в PowerShell от имени администратора.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0670-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.7.0-jellyfin-12.4-windows.zip' -DestinationPath $work -ErrorAction Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.6.7.0` откройте новый предпросмотр переноса в обновлённом приложении. У пропущенного тайтла откройте карточку Seerr и выберите «Сопоставить для переноса». [Правила переноса](KinopoiskImport.md)

## Mediaflow 0.6.5.0 и постеры истории переноса с Кинопоиска

Скопируйте `Mediaflow-0.6.5.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и запустите PowerShell от имени администратора. Установщик сохранит копию SQLite, предыдущего плагина и конфигурации, затем перезапустит `JellyfinServer`.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0650-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.5.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.6.5.0` откройте **Настройки → Перенос данных с Кинопоиска** в сборке Mediaflow с историей импорта. После переноса под отчётом появятся постеры тайтлов, для которых сохранилась новая отметка или оценка. Старые отчёты содержали только счётчики. Пометка спойлеров в отзывах тоже входит в эту сборку. [Правила переноса](KinopoiskImport.md) · [Контракт отзывов](Reviews.md)

## Mediaflow 0.6.4.0 и пометка спойлеров в отзывах

Скопируйте `Mediaflow-0.6.4.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и запустите PowerShell от имени администратора. Установщик сохранит копию SQLite, предыдущего плагина и конфигурации, затем перезапустит `JellyfinServer`.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0640-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.4.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.6.4.0` откройте редактор письменного отзыва в сборке Mediaflow с кнопкой **«Пометить как спойлер»**. Пометка сохраняется вместе с отзывом. Для размытия в карточке и в ленте включите общую защиту и пункт **«Спойлеры в отзывах»** в **Настройки → Внешний вид → Спойлеры**. Приложение выполняет размытие на устройстве. [Контракт отзывов](Reviews.md)

## Mediaflow 0.6.3.0 и автоподключение Seerr

Скопируйте `Mediaflow-0.6.3.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и откройте PowerShell от имени администратора. Установщик создаст резервную копию и перезапустит `JellyfinServer`. Для обновления текущей установки используйте `-PluginOnly`.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0630-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.3.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.6.3.0` откройте веб-панель Jellyfin → **Плагины → Мои плагины → Mediaflow**. Укажите в поле **Seerr URL** HTTPS-адрес, доступный устройствам. Если Seerr находится под префиксом, укажите и его. Сохраните настройки. Проверьте вход новым сеансом Mediaflow с логином и паролем тестового зрителя. Нужна сборка приложения с автоподключением. Сторона Jellyfin только передаёт адрес, поэтому используйте ваш действующий HTTPS-маршрут до Seerr.

## Mediaflow 0.6.2.0, управление сеансами и перенос с Кинопоиска

Скопируйте `Mediaflow-0.6.2.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и откройте PowerShell от имени администратора. Установщик сохранит копию SQLite, предыдущий плагин и его настройки в `J:\Jellyfin\Backups`, затем перезапустит службу `JellyfinServer`. В режиме `-PluginOnly` используется уже перенесённая история Tracearr. Для обновления достаточно локальной службы и Python 3.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0620-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.2.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.6.2.0` администратор может открыть **Профиль → Статистика → Сейчас смотрят**, выбрать активный сеанс и выполнить доступное действие. Пауза, продолжение, остановка и сообщение работают при поддержке соответствующей команды клиентом зрителя. Проверьте сначала на своём тестовом сеансе.

Для разового импорта откройте **Настройки → Перенос данных с Кинопоиска** в профиле назначения. Поддерживаются числовой ID публичного профиля и CSV экспортёра. Импорт применяет отметки и оценки к тайтлам, сопоставленным с доступной библиотекой Jellyfin. [Правила переноса](KinopoiskImport.md)

## Mediaflow 0.6.1.0 и перенос с Кинопоиска

Для обновления существующей службы Jellyfin 12.4.0 с Mediaflow и Jellyfin Enhanced скопируйте `Mediaflow-0.6.1.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin`. Установщик использует Python 3, конфигурацию Enhanced и его `reviews.json`. Выберите время для перезапуска службы и откройте PowerShell от имени администратора. Подставьте свои каталоги данных и резервных копий.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0610-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.1.0-jellyfin-12.4-windows.zip' -DestinationPath $work
& (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

Скрипт сохранит резервную копию, установит обе DLL, включит синхронизацию отзывов Enhanced и перезапустит Jellyfin. Для ручной установки на Jellyfin 12.4.0 используйте обычный архив `Mediaflow-0.6.1.0-jellyfin-12.4.zip` и распакуйте его целиком в `plugins\Mediaflow_0.6.1.0\` при остановленной службе, предварительно сохранив данные и вынеся старую версию плагина из `plugins`.

Перенос запускает сам зритель в Mediaflow через **Настройки → Перенос данных с Кинопоиска**. Источником служат оценки публичного профиля по числовому ID или CSV экспортёра. Импорт применяет отметки к текущему профилю Jellyfin.

## Mediaflow 0.6.0.0, вся история Tracearr и Итоги года

Скопируйте ZIP в `J:\Jellyfin`. Для полного повторного импорта возьмите самый свежий архив Tracearr с нужного Jellyfin и сохраните его в `J:\Jellyfin\Backups\tracearr-backup.zip`. Запустите PowerShell от имени администратора.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0600-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.6.0.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' `
    -TracearrBackup 'J:\Jellyfin\Backups\tracearr-backup.zip'
```

Если база `tracearr-db` уже работает и содержит наиболее свежую историю, уберите параметр `-TracearrBackup` и перенос строки перед ним. Установщик прочитает её снимок с правами только на чтение. В режиме с архивом используется отдельный контейнер. Для выбора совместимого локального образа PostgreSQL с TimescaleDB есть параметр `-TracearrImage`.

Установщик проверяет перенос на копии и создаёт резервную копию Mediaflow. Повторный запуск сопоставляет уже импортированные записи по исходному UUID, добавляет отсутствующие записи и заполняет доступные поля. Выгрузка относится к этому Jellyfin и охватывает все даты, имеющиеся в выбранном источнике. Для уже подготовленного CSV доступен `-TracearrCsv`. Режим `-PluginOnly` устанавливает версию с итогами и бессрочным хранением без повторного импорта.

После строки `Installed Mediaflow 0.6.0.0` откройте «Профиль → Статистика → Итоги года» в клиенте с соответствующим экраном. Наблюдавшееся время и архивные длительности Tracearr показаны отдельно. Уже очищенные записи Mediaflow можно получить из сохранившейся копии или из истории Tracearr в пределах полей источника. Установщик работает через локальный Jellyfin и подходит для текущей конфигурации Caddy.

## Mediaflow 0.5.3.0 и отзывы по запросу

Скопируйте `Mediaflow-0.5.3.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и запустите PowerShell от имени администратора. Установщик сохранит копию SQLite и старого плагина, затем перезапустит `JellyfinServer`.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0530-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.5.3.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.5.3.0` откройте отзывы к фильму в Mediaflow. Первый запрос покажет сохранённые данные с действующими ограничениями видимости и запустит сверку, а следующий запрос после завершения получит импортированные изменения. Новый отзыв или оценка из Mediaflow сохраняются сразу. Для обновления достаточно локальной службы Jellyfin и Python 3.

## Mediaflow 0.5.2.0 и зеркало моделей

Скопируйте `Mediaflow-0.5.2.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin`. Откройте PowerShell от имени администратора и выполните команды. Установщик сохранит прежний плагин и SQLite в `J:\Jellyfin\Backups`, обновит DLL, включит зеркало и перезапустит `JellyfinServer`.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0520-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.5.2.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly -EnableModelMirror
```

После строки `Installed Mediaflow 0.5.2.0` запустите импорт по локальному адресу Jellyfin. Замените `имя_администратора` на логин Jellyfin. Импортёр запрашивает пароль скрыто. Если у Jellyfin настроен другой порт или префикс, укажите фактический локальный URL.

```powershell
$mirrorTool = Join-Path $work 'tools\import_model.py'
$jellyfin = 'http://127.0.0.1:8096'
foreach ($model in 'qwen', 'bonsai', 'harrier') {
    py -3 -B $mirrorTool $jellyfin $model --download --download-dir 'J:\Jellyfin' --username 'имя_администратора'
    if ($LASTEXITCODE -ne 0) { throw "Ошибка импорта $model" }
}
```

При уже скачанном GGUF передайте его путь вместо `--download --download-dir 'J:\Jellyfin'`. Три файла занимают 2 947 088 864 байта и помещаются в стандартную квоту 3 ГБ. На диске также нужны место для временной загрузки и резерв 128 МиБ. Если в зеркале хранится Ministral, добавьте к команде установщика `-ModelQuotaBytes 6000000000`.

Кнопка «Скачать» в Mediaflow использует зеркало подключённого Jellyfin, когда там есть выбранный проверенный файл. Qwen и Bonsai работают на устройстве. Вариант плагина 0.6.9.0 Harrier использует модель индекса на сервере и может взять проверенный файл из зеркала.

## Обновление до Mediaflow 0.5.1.0

Для обновления с 0.4.2.1 или 0.5.0.0 используйте режим `-PluginOnly`. Установщик сохранит копию SQLite и текущего плагина в `J:\Jellyfin\Backups`, обновит DLL и перезапустит службу `JellyfinServer`. История Tracearr и её битрейты уже находятся в SQLite Mediaflow. Для такого обновления достаточно локального Python 3 и текущего Jellyfin 12.4.0.

Скопируйте `Mediaflow-0.5.1.0-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и выполните в PowerShell от имени администратора.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0510-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.5.1.0-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.5.1.0` обновите «Сейчас смотрят» и проверьте историю и трафик за период перенесённых сеансов. Серверное обновление сокращает ожидание записи статистики и сверку отзывов. Одна проверка `/Users/Me` за обновление экрана и повторное использование неизменившегося индекса доступны в новой сборке приложения.

Обновление обходится без правок Caddy. Если у вас уже работает импорт измеренных байтов через `import_delivery.py --follow`, обновите файл запущенного импортёра из папки `tools` в ZIP и перезапустите его той же командой. Новый импортёр сохраняет счётчики, которые приходят раньше записи номера ответа. Для трафика по битрейту этот шаг не требуется.

## Пользователи и приглашения

Для приглашений нужна сборка Mediaflow с экраном **Настройки → Управление профилями → Добавить нового пользователя**. В режиме **Отправить приглашение** администратор выбирает библиотеки и разрешения, затем делится готовой HTTPS-ссылкой. После открытия ссылки браузер передаёт её установленному Mediaflow. Если браузер показывает страницу, нажмите **Открыть в Mediaflow**. Ссылка действует 48 часов и создаёт один профиль.

## После переноса битрейта в Mediaflow 0.4.2.0

Выпуск 0.4.2.1 учитывает настройки видимости авторов Jellyfin Enhanced. Для уже перенесённой истории используйте `-PluginOnly`. Установщик сохранит копию SQLite, обновит плагин и перезапустит Jellyfin. Tracearr для этого обновления можно оставить выключенным.

Сохраните `Mediaflow-0.4.2.1-jellyfin-12.4-windows.zip` в `J:\Jellyfin` и выполните в PowerShell от имени администратора.

```powershell
$work = Join-Path $env:TEMP ('Mediaflow-0421-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath 'J:\Jellyfin\Mediaflow-0.4.2.1-jellyfin-12.4-windows.zip' -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
    -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' -PluginOnly
```

После строки `Installed Mediaflow 0.4.2.1` дождитесь первого прохода задачи **Mediaflow Enhanced reviews sync** и откройте отзывы к фильму в Mediaflow.

## Перенос битрейта из Tracearr

Обновлённый пакет `Mediaflow-0.4.2.0-jellyfin-12.4-windows-r2.zip` содержит плагин, доперенос битрейта и скрипт установки. Для Windows-сервера с `J:\Jellyfin\Data` скрипт использует службу `JellyfinServer`, Python через `py -3` и каталог резервных копий `J:\Jellyfin\Backups`. Оценка трафика работает без прокси. Скрипт обращается к Jellyfin напрямую по loopback.

## Обновление и доперенос битрейта

Поместите ZIP Mediaflow в `J:\Jellyfin`. Сохранённую копию Tracearr поместите в `J:\Jellyfin\Backups\tracearr-backup.zip`. Подходит штатный ZIP Tracearr или архив `pg_dump` в формате custom. Docker использует локальный образ контейнера `tracearr-db`, даже если этот контейнер остановлен. При восстановлении создаётся отдельный контейнер без сети и без томов рабочей базы. [Формат резервных копий Tracearr](https://docs.tracearr.com/configuration/backup)

Откройте PowerShell от имени администратора и выполните команды.

```powershell
$package = 'J:\Jellyfin\Mediaflow-0.4.2.0-jellyfin-12.4-windows-r2.zip'
$work = Join-Path $env:TEMP ('Mediaflow-042-r2-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath $package -DestinationPath $work
powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'Update-Mediaflow.ps1') `
  -JellyfinData 'J:\Jellyfin\Data' -BackupRoot 'J:\Jellyfin\Backups' `
  -TracearrBackup 'J:\Jellyfin\Backups\tracearr-backup.zip'
```

Если `tracearr-db` работает, ту же команду можно выполнить без `-TracearrBackup`. Скрипт получит согласованный CSV нужных полей из PostgreSQL с правами только на чтение и выполнит проверку на копии Mediaflow. Для выгрузки достаточно контейнера базы PostgreSQL. Приложение Tracearr может быть выключено.

При восстановлении ZIP скрипт сопоставляет версию PostgreSQL в архиве с версией локального образа и выводит причину ошибки, когда PostgreSQL позволяет её определить. Укажите `-TracearrImage`, если контейнер удалён и совместимый образ PostgreSQL с TimescaleDB доступен локально. Для CSV, полученного через `export_tracearr_stats.sql`, используйте `-TracearrCsv 'J:\Jellyfin\Backups\tracearr-history.csv'` вместо параметра `-TracearrBackup`. При нестандартном локальном порте или пути задайте `-JellyfinUrl`, например `http://127.0.0.1:8096/jellyfin`.

Скрипт сверяет повторяемость на копии Mediaflow до остановки Jellyfin. При записи обновляются битрейты только для совпавших исходных UUID. В строке `Applied` будет `0 new`. Если копия совпадает с исходными 6 552 перенесёнными сеансами, строка покажет `6552 already imported`. Количество добавленных битрейтов выводится отдельно. Противоречащие данные прерывают транзакцию. Старые DLL, конфигурация Mediaflow и снимок SQLite сохраняются в `before-mediaflow-*` внутри указанного каталога резервных копий.

## Отзывы и оценки

Установщик включает синхронизацию Enhanced. В 0.5.3.0 её запускают открытие отзывов или оценок в приложении и успешная запись отзыва или оценки в Mediaflow или Enhanced. Правки и удаления, сделанные в Mediaflow, имеют приоритет для этой записи. Новые записи из Mediaflow сразу видны через его API.

Сопоставление использует ID автора, тип тайтла и однозначный TMDB ID. Задача учитывает настройки видимости Enhanced и текущие права Jellyfin. Записи без однозначного соответствия учитываются в счётчике `unresolved` в журнале Jellyfin. Сохраните исходный `reviews.json`, чтобы их можно было сопоставить после восстановления метаданных или профиля.

После обновления откройте «Рейтинги и отзывы» в приложении. Историческая оценка трафика появляется в «Статистика → Трафик» за период старых сеансов.
