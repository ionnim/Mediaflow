# 0.6.39.0

Mediaflow clients can now report completed offline video copies. The server verifies the signed-in viewer, library access and download permission. The admin history shows one entry per saved copy, even when the device retries. Older download requests stay available through the existing API. Library statistics can use a compact inventory summary and load coverage without processing file versions.

В истории загрузок Mediaflow появилась отдельная выдача подтверждённых устройством копий. Плагин проверяет профиль, доступ к видео и разрешение на скачивание. При повторной отправке одной копии в истории остаётся одна запись. Нужна поддержка нового протокола в приложении зрителя. Старые события доступны через прежний API. Для библиотеки добавлены компактная сводка и ускоренный расчёт охвата.

Mediaflow clients can now browse older reviews, search by title or author, filter and sort the feed, and react to another viewer’s review. A viewer can change or remove their vote. Clients can request only changed cards, get their own review with the first page and check for the last available episode without downloading a series listing. Open review screens can receive authorized update signals over HTTP. Older clients keep their existing API.

В новых клиентах Mediaflow можно будет листать ленту до самых ранних отзывов, искать по названию и автору, фильтровать и сортировать записи. Чужому отзыву можно поставить лайк или дизлайк, изменить или снять реакцию. Клиент может получать только изменившиеся карточки, загружать свой отзыв вместе с первой страницей и проверять последнюю доступную серию без скачивания списка эпизодов. Открытая лента может получать уведомления об изменениях. Сохранена совместимость с прежними клиентами.
