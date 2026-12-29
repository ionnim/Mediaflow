<p align="center">
  <img src=".github/media/showcase/mediaflow.svg" alt="Mediaflow" width="100%">
</p>

<h3 align="center">Your Jellyfin library on iPhone, iPad, Apple TV and Mac</h3>

<p align="center"><b>Project version · 0.9.1</b> &nbsp;·&nbsp; Build 18</p>

<p align="center">
  <a href="https://github.com/ionnim/Mediaflow/actions?query=workflow%3A%22Mediaflow+Debug%22"><b>App builds</b></a> &nbsp;·&nbsp;
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin#installation">Jellyfin plugin</a> &nbsp;·&nbsp;
  <a href="#development">Development</a> &nbsp;·&nbsp;
  <a href="README.md">Русский</a>
</p>

![The Trending collection in the Mediaflow catalog on Apple TV](.github/media/showcase/apple-tv-catalog.jpg)

Start a movie on Apple TV, pick up where you left off on your iPad and download the next episode to your phone for the trip home. **Mediaflow** saves playback progress to your Jellyfin profile. If a film is missing, request it through [Seerr](https://github.com/seerr-team/seerr) directly from its detail page.

**New in 0.9.1** are widgets for iPhone, iPad and Mac, expanded Spotlight settings, and a live activity map for Jellyfin servers that support it.

## Features

**Find something to watch.** Choose a mood, ask the assistant for similar films or open your watchlist. Arrange the rows on Home, hide the carousel and keep your favorite sections in reach.

**Build your own channels.** Turn movies, episodes and favorites into a schedule. The guide shows what's on now and what comes next. You can also watch live broadcasts if your Jellyfin server has Live TV configured.

**Choose how you watch.** Switch audio tracks and subtitles, skip intros and hide spoilers. [AetherEngine](https://github.com/superuser404notfound/AetherEngine) supports Direct Play, HDR and multichannel audio. Available formats depend on your source, display and sound system.

### Apple TV

Jump to a letter, filter unwatched titles and open details with the remote. Resume playback directly from the Apple TV Top Shelf.

<table>
  <tr>
    <td width="50%" valign="middle"><img src=".github/media/showcase/apple-tv-library.jpg" width="100%" alt="Apple TV library with filters and an alphabetical index"></td>
    <td width="50%" valign="middle"><img src=".github/media/showcase/apple-tv-film.jpg" width="100%" alt="Movie details with ratings and playback controls on Apple TV"></td>
  </tr>
  <tr>
    <td align="center"><sub>Library and filters</sub></td>
    <td align="center"><sub>Movie details</sub></td>
  </tr>
</table>

### iPad

In landscape, your Continue Watching row sits just below the carousel. The guide lets you compare schedules across channels.

<table>
  <tr>
    <td width="50%" valign="middle"><img src=".github/media/showcase/ipad-home.jpg" width="100%" alt="Landscape iPad Home with a Continue Watching row"></td>
    <td width="50%" valign="middle"><img src=".github/media/showcase/ipad-guide.jpg" width="100%" alt="Introduction to personal channels on iPad with a schedule and playhead"></td>
  </tr>
  <tr>
    <td align="center"><sub>Home on iPad Air</sub></td>
    <td align="center"><sub>TV guide introduction on iPad Pro</sub></td>
  </tr>
</table>

### iPhone

Set your appearance, spoiler and audio preferences during setup. Watch downloaded episodes offline and track download progress on the Lock Screen on supported devices.

<table>
  <tr>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-interstellar.jpg" width="100%" alt="Recommendation with a mood control on iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-guide.jpg" width="100%" alt="Sample personal TV guide on iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-appearance.jpg" width="100%" alt="Theme and spoiler settings on iPhone"></td>
    <td width="25%" valign="middle"><img src=".github/media/showcase/iphone-playback.jpg" width="100%" alt="Lossless audio and upscaling preferences on iPhone"></td>
  </tr>
  <tr>
    <td align="center"><sub>Discover</sub></td>
    <td align="center"><sub>Channels</sub></td>
    <td align="center"><sub>Appearance</sub></td>
    <td align="center"><sub>Audio and video</sub></td>
  </tr>
</table>

### Mac

Browse in the sidebar while video plays in a separate window. Press <kbd>⌘</kbd> <kbd>[</kbd> to go back and <kbd>⌘</kbd> <kbd>,</kbd> to open Settings.

<sub>The screenshots show Mediaflow with sample data. Your server provides the media and programming.</sub>

## Connect

1. Enter your [Jellyfin](https://jellyfin.org/) server address and sign into a profile. Jellyfin alone is enough for library playback.
2. Connect Seerr if you use it for discovery and media requests.
3. For reviews, watch statistics and year recaps, install [Mediaflow for Jellyfin](https://github.com/ionnim/Mediaflow/tree/jellyfin-plugin#installation). Choose the feed matching your server version.

## App builds

Open [Mediaflow Debug in GitHub Actions](https://github.com/ionnim/Mediaflow/actions?query=workflow%3A%22Mediaflow+Debug%22), select a successful run and look under **Artifacts**. Sign into GitHub to download the ZIP for your platform. Each archive contains an unsigned Debug build of `Mediaflow.app`.

| Device | Minimum OS | Artifact | Xcode scheme |
| --- | --- | --- | --- |
| iPhone and iPad | iOS or iPadOS 26 | iOS | `Mediaflow-iOS` |
| Apple TV | tvOS 26 | tvOS | `Mediaflow-tvOS` |
| Mac | macOS 26 | macOS · arm64 | `Mediaflow-macOS` |

Physical iPhones, iPads and Apple TVs require developer signing. For compatibility with existing profiles, older links and saved Siri shortcuts, build locally with your existing signing identity. Public packages use `mediaflow://` and Mediaflow identifiers. [Jellyfin plugin releases](https://github.com/ionnim/Mediaflow/releases) are distributed separately.

## Development

Use Xcode 27.2 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) on a Mac. Install the generator with `brew install xcodegen` if needed.

```bash
git clone --branch codex/development --single-branch https://github.com/ionnim/Mediaflow.git
cd Mediaflow
bash Scripts/generate-project.sh
open Mediaflow.xcodeproj
```

Choose the scheme above for your target. On Mac select **My Mac → Debug**. Configure your [local signing team](AGENTS.md#сборка-и-проверка) for devices. Use the `Testing` configuration for iOS and tvOS tests. The standard Apple TV build uses Jellyfin metadata without a local model.

<details>
<summary><b>Code and checks</b></summary>

- The [architecture map](ARCHITECTURE.md) traces the paths from views to services. Start with [App](Mediaflow/App), [Features](Mediaflow/Features) and [Player](Mediaflow/Player).
- Edit [project.yml](project.yml), regenerate the project and check the pinned versions in [Package.resolved](Mediaflow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) and AetherEngine traits.
- Run the relevant [mobile](MediaflowMobileTests) and [tvOS](MediaflowTests) tests. For player changes, check playback, pause and resume from a saved position.
- [GitHub Actions](.github/workflows/mediaflow-debug.yml) builds `codex/ci/*` branches. [Public Debug preparation](Scripts/ci/prepare_public_debug.py) uses a disposable checkout. The [archive check](Scripts/ci/check_public_zip.py) covers the app, extensions and Siri dictionaries.
- Remove credentials, server addresses and profile details from reports. Report vulnerabilities [privately](SECURITY.md).

</details>

---

Mediaflow is based on [Sodalite](https://github.com/superuser404notfound/Sodalite) by Vincent Herbst. [GPLv3 with the Apple Store / DRM exception](LICENSE).

The Russian names dictionary uses [Wikidata structured data (CC0)](https://www.wikidata.org/wiki/Wikidata:Licensing).
