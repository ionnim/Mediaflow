# Обновление Mediaflow на Jellyfin 12.4 под Windows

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

Установщик включает задачу **Mediaflow Enhanced reviews sync**. Она запускается при старте Jellyfin и по умолчанию проверяет изменения раз в минуту. Задачу можно запустить сразу через **Панель управления → Планировщик задач → Mediaflow**. Подтверждённые отзывы и оценки импортируются в Mediaflow. Записи из Enhanced продолжают обновляться. Правки и удаления, сделанные в Mediaflow, имеют приоритет для этой записи. Новые записи из Mediaflow сразу видны через его API.

Сопоставление использует ID автора, тип тайтла и однозначный TMDB ID. Задача учитывает настройки видимости Enhanced и текущие права Jellyfin. Записи без однозначного соответствия учитываются в счётчике `unresolved` в журнале Jellyfin. Сохраните исходный `reviews.json`, чтобы их можно было сопоставить после восстановления метаданных или профиля.

После строки `Installed Mediaflow 0.4.2.0` проверьте завершение задачи и обновите «Рейтинги и отзывы» в приложении. Историческая оценка появляется в «Статистика → Трафик» за период старых сеансов.
