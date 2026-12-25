# 0.6.20.0

Fixed an update rollback when Windows keeps an older Mediaflow DLL open across repeated Jellyfin restarts. Jellyfin can finish removing the old version once the files are released. On Windows, restart the Jellyfin service after the first upgrade to this version. Check that My Plugins shows 0.6.20.0.

Исправлен откат обновления, когда Windows удерживает старые DLL Mediaflow при нескольких перезапусках Jellyfin. После освобождения файлов Jellyfin сам удаляет предыдущую версию. При первом переходе на этот выпуск в Windows перезапустите службу Jellyfin и проверьте версию 0.6.20.0 в разделе «Мои плагины».
