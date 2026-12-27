# 0.2.0.0

Во вкладке **Оптимизация** задайте общий профиль сервера для будущих заданий. Выберите H.264, HEVC или AV1, качество и устройство. FFmpeg проверит его на тестовых кадрах. Для одного трейлера профиль можно изменить.

В **Файлах** включите **Только трейлеры**, выберите ролик и отметьте аудио и субтитры. После предпросмотра Optimizer создаст и проверит отдельную копию. Сравните размеры и подтвердите замену. Оригинал можно вернуть. Удаление резервной копии требует отдельного подтверждения.

Поддерживаются связанные локальные MP4, M4V и MKV до 10 минут и 512 МБ, с одним 8-битным SDR-видеопотоком. Нужны FFmpeg, ffprobe и права на запись в папке трейлера. Обычная проверка остаётся доступной без записи. Обновите плагин, перезапустите Jellyfin и заново откройте параметры.

Web administrators can now choose server defaults, keep individual audio and subtitle tracks, encode and verify a local SDR trailer, compare sizes and explicitly approve replacement. Restore the original or confirm removal of its backup separately. Scans remain read-only.
