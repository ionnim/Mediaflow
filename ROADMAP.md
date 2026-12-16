# Mediaflow roadmap

These proposals came from upstream. Issue numbers refer to the original project. Check the current implementation and [Mediaflow issues](https://github.com/ionnim/Mediaflow/issues) before starting work.

## Later

### Something to browse before you type (upstream #107)

Search is the only tab that shows nothing at all until you start typing, which on a remote is the
most expensive thing it could ask for. It gets the two things that belong on an empty search
screen: your recent searches, and a grid of genre tiles you can walk into. The genres are the same
tiles Home already shows, pointing at the same grids Home has already loaded, so picking one lands
on content instead of a spinner.

The search field itself is settled. On Apple TV the tab runs on the system search (the one the App
Store and the Apple TV app use), with dictation, the system keyboard and system focus handling, so
the browse screen goes into the empty space under its keyboard.

### Fill the screen on a wide film (upstream #118)

Picture Size gets a real zoom: pick the film's ratio (1.85, 2.00, 2.35, 2.40, 4:3) and the picture
scales up until the image fills the screen, with the sides running off the edges. Same thing the
Zoom button on a TV does, on the display layer, so nothing is decoded or encoded a second time.

It is there because today's Fill does nothing at all on most wide films. Fill only finds something
to crop when the video file itself is a different shape than the screen, and a wide film usually
arrives as a 16:9 file with the black bars painted into the picture, so there is nothing to crop.
Working the ratio out on its own can come later, with the menu kept as the override. And when the
picture already fills the screen, the setting is greyed out instead of pretending to do something.

Two things you give up on purpose: a 2.39:1 film loses about a quarter of its width, and any
subtitles burned into the bar area go with it.

### Emby, Plex and Silo servers (upstream #51)

Mediaflow gets a second kind of server next to Jellyfin: Emby first, then Plex, and Silo with its
own features rather than through the Jellyfin side door.

Emby is closest. Adding an Emby server already works today, because discovery and the system
endpoints still look the way Jellyfin's do. It falls over one step later, at the profile login:
Mediaflow signs in the Jellyfin way, and Emby moved its authentication somewhere else after the
fork.

That one call is the small part. The moment a second backend exists, every screen that touches a
library, plus playback reporting and the device profile, has two servers to be correct against,
and there is no Emby box here to test any of it on. That is why it sits here and not in Next: it
is worth doing properly, and doing it properly is a good deal bigger than the request that fails
today.

Plex is larger again, because its API shares nothing with Jellyfin's. Silo already works today
through its Jellyfin compatibility layer, except subtitle search, which that layer does not answer
yet. A native Silo path would be about the things the compatibility layer leaves out.

## Considering

### A Home that keeps up on its own (upstream #117)

Mediaflow now updates Continue Watching on an open, active Home when Jellyfin reports
user data changes, including playback stops and watched marks. Next Up follows the user's
layout. Home checks the affected rows again on reconnect and during socket outages.
See the [verification notes](Tools/Diagnostics/2026-12-16-home-resume.md).

Live library changes and continuous progress during playback on another device remain open.
Jellyfin excludes routine playback progress reports from UserDataChanged.
