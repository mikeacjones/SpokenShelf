---
title: SpokenShelf Support
---

# SpokenShelf Support

SpokenShelf is an iPhone and iPad audiobook player for
[Audiobookshelf](https://www.audiobookshelf.org/), the self-hosted audiobook
server. It is an independent app and is not affiliated with the Audiobookshelf
project.

## Getting help

Open an issue on the
[SpokenShelf issue tracker](https://github.com/mikeacjones/SpokenShelf/issues)
(a free GitHub account is needed). Search first: your question may already
be answered there.

Please include the app version (Settings, About), your iPhone or iPad and iOS or iPadOS version,
and your Audiobookshelf server version. If something went wrong with syncing
or downloads, Settings can export a diagnostics file; it contains no tokens,
addresses or user names, and you choose where to send it.

## Common questions

**Do I need a server?**
To listen to your own books, yes: SpokenShelf connects to an Audiobookshelf
server that you run or have an account on. To try the app first, tap
"Try the Demo Library" on the sign-in screen; it plays public-domain
audiobooks built into the app, with no server.

**Which server version do I need?**
Audiobookshelf 2.26.0 or later is recommended. Older servers work with a
legacy sign-in.

**My server uses plain HTTP or an IP address. Will it work?**
Yes. Enter the address as you would in a browser, for example
`http://192.168.1.20:13378`. You can also add a local network address in
Settings; SpokenShelf uses it whenever your server answers there.

**My server is behind a reverse proxy that needs extra headers.**
Add them under Advanced, Custom Headers on the sign-in screen before signing in
(they are also sent during OpenID sign-in), or manage them later in Settings
under your server settings. They are stored in the Keychain.

**My server uses single sign-on (OpenID / OIDC).**
Add `spokenshelf://oauth` to your Audiobookshelf server's Allowed Mobile
Redirect URIs under Settings, Authentication, OpenID Connect.

**Can I listen offline?**
Yes. A book you start downloads automatically (over Wi-Fi, unless you allow
cellular downloads), and listening done offline syncs to your server when you
are back online.

**I jumped to the wrong place.**
Any jump of more than a minute shows "Back to" with your previous position.
Tap it to go back.

**The lock screen or my headphones keep moving my place.**
Settings lets you turn off lock-screen scrubbing (it is off by default),
choose what the skip buttons do, or allow play and pause only. Player Lock
does the same while you are listening.

## Apple Watch

**How do I put a book on my watch?**
On the iPhone, touch and hold the book, or open the menu on its page, and
choose "Download to Apple Watch". Your watch downloads it from your server
when SpokenShelf is next open there. A series has "Download Unplayed to
Apple Watch" in its menu. For a playlist or collection, "Keep on Apple
Watch" keeps its next unfinished book on your watch. You can also add
books and lists in Settings: under Downloads, tap Apple Watch, then "Add
Books…" or "Add List…".

**How do I take a book off my watch?**
Choose "Remove from Apple Watch" from the same menu, or "Cancel Download to
Apple Watch" while the book is still waiting. Settings, Apple Watch lists
the books on your watch.

## Privacy & Licences

SpokenShelf collects no data. See the [privacy policy](privacy.html),
[changelog](changelog.html), and [licences](licenses.html).
