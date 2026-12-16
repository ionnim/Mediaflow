# Testing Mediaflow

Use a local build from this checkout. See the [README](README.md) for supported features and [AGENTS.md](AGENTS.md) for signing and testing instructions.

## Install the build

1. Open `Mediaflow.xcodeproj` and choose `Mediaflow-iOS` for iPhone or iPad, `Mediaflow-tvOS` for Apple TV or `Mediaflow-macOS` for Mac.
2. Select your test device and run the Debug configuration. Use Testing for automated tests.
3. Use a dedicated test profile on a Jellyfin server. Seerr is optional for requests.

## What to test

The high-value areas, what we most want feedback on:

### Setup & connection
- Server discovery (auto + manual). Auto-discovery needs the server reachable by LAN broadcast (bare-metal, or Docker with host networking). A bridge-networked Docker server won't be found, that's expected, use manual entry
- Login with username + password, with and without Quick Connect
- Reconnecting after the app comes back from background
- Parental controls: set a Guardian PIN, lock a profile, confirm gated actions ask for it, and try recovery via your Jellyfin password

### Browsing
- Home customization (Continue Watching, Next Up, Latest, custom rows, the combined Continue Watching + Next Up toggle)
- The All / Unwatched / Watched filter on library grids
- Series detail view, switch seasons, scroll long episode lists
- Watch Stats (Settings, Watch Stats): do the totals, completion rate and top genres look right for your library?
- Search, both your library and the Seerr catalog (when Seerr is connected)

### Music (if your server has a music library)
- Browse albums, play a few tracks, check the Now Playing screen and background playback

### Live TV (if your server has it)
- The guide: scroll a big channel list, both directions, does focus stay in your time column?
- Zap through channels: how fast do they start, does anything stall or stay black?
- Pause live TV, scrub back, return to live
- Record a program and a series from the guide, check the Recordings tab, play a finished recording
- A channel that is known-broken on your server: does Mediaflow say so quickly instead of spinning?

### Playback
- A title with more than one version on your server: does the version picker appear, and does your pick play?
- A series shuffle: does the shuffle button queue random episodes across seasons?
- A local trailer from the detail page
- A regular SDR movie
- An HDR10 / Dolby Vision movie if you have one. Does the TV switch into HDR mode? Does the picture look right?
- An EAC3+JOC (Atmos) stream if you have one. Does your AVR's Atmos light come on?
- Track switching mid-playback (audio language, subtitle language)
- Subtitle search: when a track is missing, search and download one from inside the player
- Dual subtitles: pick a secondary track from the Secondary section at the top of the subtitle menu and confirm two lines render (try an SRT and an ASS track). Switching the secondary track and turning it off should work, and seeking should keep both lines in sync
- An ASS / SSA subtitle track with heavy styling (anime fansubs are ideal): do fonts, colors and positions look right? Try the styled / plain toggle in Playback settings
- Resume from where you stopped, on multiple devices
- Network Buffer (Settings > Playback > Streaming): on a slow WebDAV / rclone-backed server, raise the level and watch the lighter buffered-ahead band on the scrub bar grow as the on-disk buffer fills. It applies to direct play; a server-transcoded title shows no band
- Auto-play next episode for series
- The 10-second skip buttons in the system Now Playing controls (Control Center on iPhone / iPad, the Now Playing panel on Apple TV)

### On iPhone & iPad
- Rotate the device during playback: does the video follow, and does the rotation-lock toggle pin it where you want?
- Picture in Picture: start PiP, leave the app, come back. Do text subtitles show in the PiP window and stay in sync when you seek both directions?
- AirPlay: send a title to an AirPlay display, does it start, and do HDR / surround survive?
- Wired HDMI out: plug in a USB-C to HDMI adapter. Does playback fill the connected screen, does HDR / Dolby Vision pass through, and do subtitles show on the external screen and stay in sync when you seek? With subtitles on the app takes the screen over (the phone keeps its own picture then): does HDR / Dolby Vision still come through in that state? A software-decoded title (an MPEG-2 or VC-1 file, for example) should show only on the connected screen too, with the controls left on the device; what happens to its picture when you lock the device?
- Portrait and landscape: are the player controls fully visible, nothing clipped behind the notch or home indicator?
- iPad multitasking (Split View / Slide Over) if you use it

### Seerr integration
- Browse trending / popular
- Request a movie or series
- Status display for what you've requested

### Edge cases
- Slow Wi-Fi
- Multiple Apple TVs on the same Jellyfin account
- Going to background mid-playback (Siri Remote home button) and coming back

## How to report a bug

Open an issue on GitHub: **<https://github.com/ionnim/Mediaflow/issues>**

Please include:

1. **What you did**: exact steps
2. **What you expected**
3. **What actually happened**
4. **Build version**: Settings, scroll to the bottom, e.g. `0.12.0 (1)`
5. **Device & OS version**: which device, and its tvOS / iOS / iPadOS / macOS version (System, About on Apple TV; Settings, General, About on iPhone / iPad)
6. **Jellyfin server version** if relevant
7. **A screenshot** if it's a visual bug. On iPhone / iPad use the usual shortcut (side + volume-up, or top + home on older models). On Apple TV press `TV` + `Play/Pause` on the Siri Remote and the screenshot lands on your Mac via Photos.

Bugs already known live in the [open issues](https://github.com/ionnim/Mediaflow/issues). Search before filing a duplicate.

## What you should NOT expect from a beta

- **Crashes are possible.** Your device won't be damaged, but you may have to relaunch.
- **Some features may be incomplete.** For example, HDR display switching depends on TV model and the Match Content setting. On a wired external display, subtitles are drawn by the app, which takes the external screen over to do it (video included, and the phone keeps its own picture); the system's own external playback leaves subtitles on the phone, so this is the only way they reach the screen. It happens only while a subtitle is switched on, and if the takeover does not produce a picture the app hands the screen straight back, so playback continues without the external subtitles. Whether HDR / Dolby Vision mode matching survives the takeover is still being verified. AirPlay keeps its native subtitle path.
- Offline watch progress can remain on the device until the next successful sync. Confirm the position in Jellyfin before reinstalling.

## Privacy reminder

Remove personal details, credentials, private server addresses and tokens before sharing logs or screenshots. See [SECURITY.md](SECURITY.md) for sensitive reports.
