# 0.6.39.0

Mediaflow clients can now report completed offline video copies. The server verifies the signed-in viewer, library access and download permission. The admin history shows one entry per saved copy, even when the device retries. Older download requests stay available through the existing API. Library statistics can use a compact inventory summary and load coverage without processing file versions.

В истории загрузок Mediaflow появилась отдельная выдача подтверждённых устройством копий. Плагин проверяет профиль, доступ к видео и разрешение на скачивание. При повторной отправке одной копии в истории остаётся одна запись. Нужна поддержка нового протокола в приложении зрителя. Старые события доступны через прежний API. Для библиотеки добавлены компактная сводка и ускоренный расчёт охвата.
