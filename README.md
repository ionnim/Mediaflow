<p align="center">
  <img src=".github/media/showcase/mediaflow.svg" alt="Mediaflow" width="100%">
</p>

<h3 align="center">Ваша медиатека Jellyfin на iPhone, iPad, Apple TV и Mac</h3>

<p align="center"><b>Версия проекта · 0.9.1</b> &nbsp;·&nbsp; Сборка 18</p>

<p align="center">
  <a href="https://github.com/ionnim/Mediaflow/actions?query=workflow%3A%22Mediaflow+Debug%22"><b>Сборки приложения</b></a> &nbsp;·&nbsp;
  <a href="#возможности">Возможности</a> &nbsp;·&nbsp;
  <a href="https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin#установка">Плагин Jellyfin</a> &nbsp;·&nbsp;
  <a href="#разработка">Разработка</a> &nbsp;·&nbsp;
  <a href="README.en.md">English</a>
</p>

![Каталог Mediaflow на Apple TV с подборкой «В тренде»](.github/media/showcase/apple-tv-catalog.jpg)

Начните фильм на телевизоре, продолжите с того же момента на планшете и скачайте следующую серию на телефон перед поездкой. **Mediaflow** сохраняет позицию просмотра в вашем профиле Jellyfin. Если фильма ещё нет на сервере, его можно запросить из карточки через [Seerr](https://github.com/seerr-team/seerr).

**В 0.9.1** появились виджеты для iPhone, iPad и Mac, расширенные настройки Spotlight и карта активных просмотров для серверов Jellyfin с поддержкой этой функции.

## Возможности

**Что посмотреть сегодня.** Откройте подборку по настроению, попросите помощника найти похожий фильм или вернитесь к своему списку «Хочу посмотреть». На главной можно переставить ряды, убрать карусель и оставить на виду только нужные разделы.

**Своя телепрограмма.** Соберите канал из избранного, фильмов или эпизодов. Откройте телегид, чтобы увидеть, что идёт сейчас и что начнётся следом. Если на сервере настроен Live TV, в приложении доступен и прямой эфир.

**Просмотр в оригинале.** Выбирайте звуковые дорожки и субтитры, включайте пропуск заставок и скрывайте спойлеры. [AetherEngine](https://github.com/superuser404notfound/AetherEngine) поддерживает Direct Play, HDR и многоканальный звук. Доступные режимы зависят от файла, экрана и аудиосистемы.

### Apple TV

Ищите фильм по первой букве, отбирайте непросмотренное и открывайте карточки пультом. С верхней полки Apple TV можно сразу вернуться к просмотру.

<table>
  <tr>
    <td width="50%" valign="middle"><img src=".github/media/showcase/apple-tv-library.jpg" width="100%" alt="Фильтры и алфавитный указатель в медиатеке на Apple TV"></td>
    <td width="50%" valign="middle"><img src=".github/media/showcase/apple-tv-film.jpg" width="100%" alt="Карточка фильма с описанием, оценками и кнопкой воспроизведения"></td>
  </tr>
  <tr>
    <td align="center"><sub>Медиатека и фильтры</sub></td>
    <td align="center"><sub>Карточка фильма</sub></td>
  </tr>
</table>

### iPad

В альбомной ориентации под каруселью сразу виден ряд «Продолжить просмотр». В телегиде видно, как пересекаются программы разных каналов.

<table>
  <tr>
    <td width="50%" valign="middle"><img src=".github/media/showcase/ipad-home.jpg" width="100%" alt="Главная Mediaflow на iPad в альбомной ориентации с рядом «Продолжить просмотр»"></td>
    <td width="50%" valign="middle"><img src=".github/media/showcase/ipad-guide.jpg" width="100%" alt="Экран знакомства с каналами на iPad, сетка передач и текущее время"></td>
  </tr>
  <tr>
    <td align="center"><sub>Главная на iPad Air</sub></td>
    <td align="center"><sub>Знакомство с телегидом на iPad Pro</sub></td>
  </tr>
</table>

### iPhone

При первом запуске выберите оформление, настройте защиту от спойлеров и звук. В дороге смотрите загруженные серии без интернета. На поддерживаемых устройствах за ходом загрузки можно следить с экрана блокировки.

<table>
  <tr>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-interstellar.jpg" width="100%" alt="Карточка рекомендации и выбор настроения на iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-guide.jpg" width="100%" alt="Пример программы личных каналов на iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-appearance.jpg" width="100%" alt="Параметры темы и скрытия спойлеров на iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-playback.jpg" width="100%" alt="Выбор звука без потерь и масштабирования на iPhone"></td>
  </tr>
  <tr>
    <td align="center"><sub>Подбор фильма</sub></td>
    <td align="center"><sub>Каналы</sub></td>
    <td align="center"><sub>Оформление</sub></td>
    <td align="center"><sub>Звук и видео</sub></td>
  </tr>
</table>

### Mac

Открывайте медиатеку из боковой панели. Видео играет в отдельном окне, поэтому искать следующий фильм можно прямо во время просмотра. Для возврата используйте <kbd>⌘</kbd> <kbd>[</kbd>, для настроек — <kbd>⌘</kbd> <kbd>,</kbd>.

<sub>На снимках показаны экраны Mediaflow с демонстрационными данными. Фильмы и телепрограммы предоставляет ваш сервер.</sub>

## Подключение

1. Укажите адрес своего сервера [Jellyfin](https://jellyfin.org/) и войдите в профиль. Для основной медиатеки достаточно Jellyfin.
2. Если вы пользуетесь Seerr, подключите его для поиска и заявок на фильмы и сериалы.
3. Для отзывов, статистики и итогов года установите [Mediaflow for Jellyfin](https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin#установка). Выберите адрес репозитория для своей версии сервера.

## Сборки приложения

Откройте [Mediaflow Debug в GitHub Actions](https://github.com/ionnim/Mediaflow/actions?query=workflow%3A%22Mediaflow+Debug%22), выберите успешный запуск и найдите **Artifacts**. Для скачивания ZIP войдите в GitHub. Все три архива содержат `Mediaflow.app` в конфигурации Debug без подписи.

| Устройство | Система | Архив | Схема Xcode |
| --- | --- | --- | --- |
| iPhone и iPad | iOS или iPadOS 26+ | iOS | `Mediaflow-iOS` |
| Apple TV | tvOS 26+ | tvOS | `Mediaflow-tvOS` |
| Mac | macOS 26+ | macOS · arm64 | `Mediaflow-macOS` |

Для установки на iPhone, iPad или Apple TV нужна подпись разработчика. Чтобы сохранить совместимость со старыми профилями, ссылками и командами Siri, используйте локальную сборку с прежней подписью. В публичной версии действуют ссылки `mediaflow://` и идентификаторы Mediaflow. [Выпуски серверного плагина](https://github.com/ionnim/Mediaflow/releases) публикуются отдельно.

## Разработка

Для сборки на Mac понадобятся Xcode 27.2 и [XcodeGen](https://github.com/yonaskolb/XcodeGen). Если XcodeGen ещё не установлен, выполните `brew install xcodegen`.

```bash
git clone --branch codex/development --single-branch https://github.com/ionnim/Mediaflow.git
cd Mediaflow
bash Scripts/generate-project.sh
open Mediaflow.xcodeproj
```

Выберите схему из таблицы. Для Mac укажите **My Mac → Debug**. Для физических устройств задайте свою команду разработчика в [локальных настройках](AGENTS.md#сборка-и-проверка). Тесты iOS и tvOS выполняются в конфигурации `Testing`. Обычная сборка Apple TV использует метаданные Jellyfin без локальной модели.

<details>
<summary><b>Где искать код и как проверить изменения</b></summary>

- [Карта проекта](ARCHITECTURE.md) ведёт от экранов к сервисам. Точки входа находятся в [App](Mediaflow/App), интерфейс — в [Features](Mediaflow/Features), воспроизведение — в [Player](Mediaflow/Player).
- Меняйте конфигурацию в [project.yml](project.yml). После генерации проверьте версии зависимостей в [Package.resolved](Mediaflow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) и возможности AetherEngine.
- Выберите подходящие тесты из [MediaflowMobileTests](MediaflowMobileTests) и [MediaflowTests](MediaflowTests). Для изменений плеера проверьте запуск, паузу и продолжение с сохранённой позиции.
- [GitHub Actions](.github/workflows/mediaflow-debug.yml) собирает отдельные ветки `codex/ci/*`. [Подготовка публичной версии](Scripts/ci/prepare_public_debug.py) выполняется во временной копии. [Проверка ZIP](Scripts/ci/check_public_zip.py) охватывает приложение, расширения и словари Siri.
- Перед публикацией отчёта уберите адреса серверов, токены и данные профилей. Для уязвимостей используйте [закрытый канал](SECURITY.md).

</details>

---

Mediaflow развивается на основе [Sodalite](https://github.com/superuser404notfound/Sodalite) Винсента Хербста. [Лицензия GPLv3 с исключением для Apple Store и DRM](LICENSE).

Словарь русских имён использует [структурированные данные Wikidata (CC0)](https://www.wikidata.org/wiki/Wikidata:Licensing).
