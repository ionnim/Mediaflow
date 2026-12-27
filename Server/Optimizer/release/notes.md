# 0.5.0.0

**Сравнение кадров перед заменой.** Во вкладке «Оптимизация» откройте «Сравнить кадры» у проверенной копии или у трейлера со статусом «Нужно решение». В обычной карточке и внутри очереди можно посмотреть пять пар кадров, потянуть разделитель и включить масштаб 1:1. Замена каждого трейлера по-прежнему требует подтверждения.

**Папки хранения.** По умолчанию снимки находятся в каталоге данных Jellyfin, а временная копия остаётся рядом с исходным трейлером. Обе папки можно указать отдельно. Кадры создаются при первом сравнении и удаляются после замены или отказа. Уже принятые задания и очереди сохраняют прежние пути к копиям. Оригинал для восстановления остаётся рядом с трейлером.

Запустите «Обновить плагины», перезапустите Jellyfin и заново откройте страницу Optimizer.

**English.** Compare five matched frame pairs with a draggable divider before approving a single or queued trailer. Configure preview and pending-copy folders independently. Existing jobs keep their destinations. The default preview location is Jellyfin's data directory. Pending copies and recovery backups remain beside the trailer by default.
