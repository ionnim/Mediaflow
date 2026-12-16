# Ссылки на фильмы и сериалы Mediaflow

Ссылка имеет вид `https://<домен>/share/v1/movie?tmdb=…` или `https://<домен>/share/v1/series?tmdb=…`. Источник может добавить IMDb ID, TVDB ID и пару `item` + `scope`. Последняя связывает GUID записи со стабильным идентификатором Jellyfin через SHA-256. Адрес сервера и данные входа в ссылку не входят.

Mediaflow сначала проверяет точную запись на её сервере среди активной сессии и серверов, включённых в объединённую медиатеку профиля. Затем ищет совпадение по внешним ID в доступном каталоге начиная с активного сервера. Для совпадения нужен общий ID правильного типа без противоречий в известных ID. Если сервер показывает несколько отдельных записей с одинаковыми ID, приложение пропускает этот сервер при поиске по провайдеру. Версию файла зритель выбирает в открытой карточке. Ссылка только с парой `item` + `scope` работает, когда у получателя есть доступ к исходной записи на том же Jellyfin. При отсутствии сессии Mediaflow держит ссылку в памяти до обычного входа. Установка приложения из App Store завершается повторным открытием исходной ссылки.

## Подпись и Associated Domains

Укажите согласованный точный HTTPS-хост в `SupportingFiles/Mediaflow-Sharing-Local.xcconfig` как `MEDIAFLOW_SHARE_HOST`. Это имя попадает в `MediaflowShareHost` в Info.plist. Пока хост пуст, системная панель «Поделиться» передаёт `mediaflow://share/v1/movie` или `mediaflow://share/v1/series` с теми же идентификаторами. Такой URL требует установленного Mediaflow с поддержкой этого маршрута. Пути HTTPS нужны для перехода в App Store.

Для каждой подписанной сборки включите Associated Domains у её App ID и выпустите профиль подписи с этой возможностью. Создайте копию прав приложения с помощью `python3 Web/Share/entitlements.py --host "$MEDIAFLOW_SHARE_HOST" [--base файл.entitlements] путь_к_копии.entitlements`. Копии можно хранить в игнорируемом Git каталоге `SupportingFiles/Mediaflow-Sharing-Local/`. Задайте путь нужной сборки в том же локальном xcconfig.

| Сборка | Настройка пути | Базовый файл |
| --- | --- | --- |
| iOS/iPadOS Debug и Testing | `MEDIAFLOW_IOS_LOCAL_ENTITLEMENTS` | Пустой набор прав |
| iOS/iPadOS Release | `MEDIAFLOW_IOS_RELEASE_ENTITLEMENTS` | `SupportingFiles/Mediaflow.entitlements` |
| macOS Debug | `MEDIAFLOW_MACOS_LOCAL_ENTITLEMENTS` | `SupportingFiles/Mediaflow-macOS-Debug.entitlements` |
| macOS Testing и Release | `MEDIAFLOW_MACOS_SIGNED_ENTITLEMENTS` | `SupportingFiles/Mediaflow-macOS.entitlements` |

iOS Debug и Testing используют `com.ionnim.mediaflow` и команду из `MEDIAFLOW_IOS_DEVELOPMENT_TEAM`. Для проверки Universal Links в macOS Debug укажите `MEDIAFLOW_MACOS_LOCAL_SIGN_IDENTITY = Apple Development`, `MEDIAFLOW_MACOS_LOCAL_SIGN_STYLE = Automatic` и свой `MEDIAFLOW_MACOS_LOCAL_TEAM`. Локальная подпись `-` подходит для проверки логики приложения. Конфигурация Release в `project.yml` унаследовала идентификаторы подписи исходного проекта. Для публикации сверьте свою команду, App ID и разрешённые ей группы и возможности для каждого выпуска.

AASA использует подписанный идентификатор приложения в форме `<App Identifier Prefix>.<Bundle ID>`. Проверьте его и `com.apple.developer.associated-domains` в готовом комплекте командой `codesign -d --entitlements :- /путь/к/Mediaflow.app`. Префикс часто совпадает с Team ID, окончательное значение берите из подписи. Для проверки с сервера разработки можно сгенерировать права с `--developer` и включить Associated Domains Development на устройстве. AASA должна отдаваться по HTTPS с действительным сертификатом. [Supporting associated domains](https://developer.apple.com/documentation/xcode/supporting-associated-domains)

Связанные HTTPS-ссылки SwiftUI передаёт в `.onOpenURL` основного окна Mediaflow. [SwiftUI onOpenURL](https://developer.apple.com/documentation/swiftui/view/onopenurl%28perform%3A%29)

## Веб-маршрут

Опубликуйте `Web/Share/app.py` как WSGI-приложение `app:application` за HTTPS. Передавайте исходный `Host`, путь и строку запроса. Для `/.well-known/apple-app-site-association` нужен прямой HTTP 200 с `application/json` без переадресации или входа. Сервис принимает параметры из окружения.

| Переменная | Значение |
| --- | --- |
| `MEDIAFLOW_SHARE_HOST` | Тот же хост, что в Info.plist и Associated Domains |
| `MEDIAFLOW_SHARE_APP_IDS` | Подписанные идентификаторы разрешённых сборок через запятую |
| `MEDIAFLOW_APP_STORE_ID` | Числовой ID опубликованной карточки Mediaflow, подтверждённый владельцем |

После задания ID веб-страница показывает ссылку на App Store. На iPhone, iPad и Mac страница также пробует открыть тот же адрес автоматически. Для браузеров на остальных устройствах остаётся кнопка. Без ID выводится состояние о недоступности карточки. Страница работает независимо от серверов Jellyfin.

Для локальной проверки запустите `MEDIAFLOW_SHARE_HOST=share.mediaflow.test python3 Web/Share/app.py`. Посадочную страницу без карточки App Store вернёт команда `curl -H 'Host: share.mediaflow.test' 'http://127.0.0.1:8080/share/v1/movie?tmdb=42'`. Тесты WSGI и конфигурации запускаются через `python3 -B -m unittest discover -s Web/Share -v`.

После публикации проверьте ссылку из Заметок или Сообщений на подписанных iPhone, iPad и Mac. На установленном Mediaflow проверьте холодный запуск, повторное открытие и вход без сохранённой сессии. На устройстве без приложения проверьте кнопку и автоматический переход на опубликованную карточку. iOS Universal Links Diagnostics и рекомендации по AASA перечислены в technote Apple. [TN3155 Debugging universal links](https://developer.apple.com/documentation/technotes/tn3155-debugging-universal-links)
