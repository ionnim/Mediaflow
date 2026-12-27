# 0.5.1.0

При перезапуске Jellyfin Optimizer останавливает проверку медиатеки и очередь трейлеров сразу после сигнала о завершении работы. Если сервер исчерпал время ожидания, Optimizer больше не сообщает об этом как о сбое остановки. Ошибки самих заданий по-прежнему регистрируются.

Настройки и очередь сохраняются. Запустите «Обновить плагины» и перезапустите Jellyfin, когда нет активных просмотров.

Optimizer now begins stopping scans and trailer processing as soon as Jellyfin signals shutdown. An expired host deadline no longer produces a shutdown error from Optimizer. Worker failures remain visible. Settings and queued jobs are preserved. Run Update Plugins and restart Jellyfin when no one is watching.
