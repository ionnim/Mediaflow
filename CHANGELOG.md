# Mediaflow 1.1.1 (16) · Public preview

December 3, 2026

Mediaflow brings Jellyfin and Seerr together on iPhone, iPad, Mac and Apple TV. This preview is based on Sodalite 1.1.1.

## iPhone and iPad

- Home, Catalog and Search have dedicated mobile layouts. Home includes Continue Watching, Recently Watched and a view of your Seerr requests.
- The profile menu is available from Home and Catalog, and related settings are grouped on the mobile Settings screen.
- Keep watching in a movable in-app mini-player while browsing. Returning to full screen continues the same playback session.
- Mediaflow has its own app icon, launch screen and launch animations sized for iPhone and iPad.

## Library and discovery

- Redesigned title pages bring together artwork, synopsis, cast, episodes and related titles. Servers with Jellyfin Enhanced Reviews can show reviews on supported title pages.
- Browse Seerr recommendations, genres and providers in the mobile Catalog, alongside saved titles and your requests.
- Create personal channels from your Jellyfin library. Choose titles or genres, set a weekly schedule, and watch from the channel guide. Channel settings are saved per profile.

## Configuration changes

- macOS Debug builds use the Mediaflow name and app identifier.
- This fork removes the inherited Trakt integration and StoreKit purchase screens.

## Builds

GitHub Actions builds unsigned Debug apps for iOS, macOS and tvOS using Xcode 27.2. Each successful job packages its `.app` in a ZIP. Installing on a physical iPhone, iPad or Apple TV requires your Apple development signature.

See the [build instructions](README.md#build-from-source) and the [CI workflow](.github/workflows/mediaflow-debug.yml).
