# SpokenShelf

**Your self-hosted audiobooks.**

<p>
  <a href="https://apps.apple.com/app/id6764168676">
    <img src="https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg" alt="Download on the App Store" height="48">
  </a>
</p>

SpokenShelf is a bare-bones, no-frills iPhone, iPad, Apple Watch, and CarPlay audiobook player for [Audiobookshelf](https://www.audiobookshelf.org/)—built to be fast, responsive, and light on your device. It is for people who run an Audiobookshelf server or have an account on one; it does not sell or supply books.

> SpokenShelf is an independent app and is not affiliated with the Audiobookshelf project.

- [Support & FAQ](support.md)
- [Report a bug or request a feature](https://github.com/mikeacjones/SpokenShelf/issues)
- [Privacy Policy](privacy.md)
- [Changelog](changelog.md)
- [Licences & Credits](licenses.md)

## Features

- **Offline-first library:** Your library is kept on your iPhone or iPad so the app opens to your books without waiting for the network. Books you start download automatically (and optionally the next book in a series), with pause, resume, and cancel. Listening progress is saved on the device first and synced to your server when it can be reached.
- **Native iPadOS experience:** Wide layouts across Home, Library, Book and Series pages, and the audio player (with a persistent side panel for Chapters, Bookmarks, and Position History), Split View, Slide Over, resizable windows, hardware keyboard shortcuts, iPadOS Menu Bar commands, and pointer hover effects.
- **Forgiving player:** Every jump of more than a minute—from a scrub, a chapter skip, or a stray headphone press—can be undone with one tap. Includes per-book playback speed (0.5× to 3×), voice boost, a fading sleep timer (time or chapters), bookmarks with notes and on-device passage transcription, Player Lock, and configurable lock-screen and headphone controls.
- **Apple Watch:** Control the iPhone's player from your wrist, or download books and playlists directly to the watch and listen without the phone. Includes speed, sleep timer, headphone controls, and a watch widget.
- **CarPlay:** On iPhone, carry on with the book you were listening to, play your downloads, and browse your lists, series, and authors, with speed, bookmarks, and chapters on Now Playing.
- **Organised library:** Browse books, series (in order), authors, collections, playlists, genres, and tags; filter by multiple genres and tags at once; manage an Up Next queue; and search on-device first.
- **Make it yours:** Light or dark appearance, thirty colour themes, nine typefaces (optional families download on demand the first time you pick them), and cover or list layouts. Settings stay in sync across your devices through your own iCloud account (optional).
- **Flexible server setup:** Multiple accounts across one or more servers, single sign-on (OpenID), custom request headers for reverse proxies, and an optional local network address.
- **System integration:** iPhone, iPad (including large and extra-large), and Apple Watch widgets, Control Center controls, Shortcuts actions, and optional Spotlight indexing.
- **Private by design:** No ads, no analytics, no tracking, no third-party SDKs, and no account other than the one on your server. A built-in demo library of public-domain audiobooks lets you try the app without a server.

## Requirements

- **iPhone:** iOS 26.1 or later
- **iPad:** iPadOS 26.1 or later
- **Apple Watch (optional):** watchOS 26.1 or later
- **Server:** [Audiobookshelf](https://www.audiobookshelf.org/) 2.26.0 or later recommended (older servers work with legacy sign-in), or try the built-in demo library with no server.

## Screenshots

### iPhone

| Home | Player | Downloads |
| :---: | :---: | :---: |
| ![Home](screenshots/iPhone-18-Pro-01-Home.png) | ![Player](screenshots/iPhone-18-Pro-02-Player.png) | ![Downloads](screenshots/iPhone-18-Pro-03-Downloads.png) |

| Library | Genres & Tags | Series |
| :---: | :---: | :---: |
| ![Library](screenshots/iPhone-18-Pro-04-Library.png) | ![Genres](screenshots/iPhone-18-Pro-05-Genres.png) | ![Series](screenshots/iPhone-18-Pro-06-Series.png) |

| Playlists | Bookmarks | Appearance |
| :---: | :---: | :---: |
| ![Playlists](screenshots/iPhone-18-Pro-07-Playlist.png) | ![Bookmarks](screenshots/iPhone-18-Pro-08-Bookmarks.png) | ![Appearance](screenshots/iPhone-18-Pro-09-Appearance.png) |

### iPad

| Home | Player |
| :---: | :---: |
| ![iPad Home](screenshots/iPad-Pro-13-inch-01-Home.png) | ![iPad Player](screenshots/iPad-Pro-13-inch-02-Player.png) |

| Downloads | Library |
| :---: | :---: |
| ![iPad Downloads](screenshots/iPad-Pro-13-inch-03-Downloads.png) | ![iPad Library](screenshots/iPad-Pro-13-inch-04-Library.png) |

| Book Page | Genres & Tags |
| :---: | :---: |
| ![iPad Book Page](screenshots/iPad-Pro-13-inch-05-Book.png) | ![iPad Genres & Tags](screenshots/iPad-Pro-13-inch-06-Genres.png) |

| Series | Playlists |
| :---: | :---: |
| ![iPad Series](screenshots/iPad-Pro-13-inch-07-Series.png) | ![iPad Playlists](screenshots/iPad-Pro-13-inch-08-Playlist.png) |

| Bookmarks | Appearance |
| :---: | :---: |
| ![iPad Bookmarks](screenshots/iPad-Pro-13-inch-09-Bookmarks.png) | ![iPad Appearance](screenshots/iPad-Pro-13-inch-10-Appearance.png) |

### Apple Watch

| Now Playing | On This Watch | Shelf | Chapters |
| :---: | :---: | :---: | :---: |
| ![Watch Now Playing](screenshots/Apple-Watch-01-NowPlaying.png) | ![Watch On This Watch](screenshots/Apple-Watch-02-OnThisWatch.png) | ![Watch Shelf](screenshots/Apple-Watch-03-Shelf.png) | ![Watch Chapters](screenshots/Apple-Watch-04-Chapters.png) |

## Building from source

SpokenShelf is built in Swift 6 with SwiftUI and no third-party dependencies.

- Open `SpokenShelf.xcodeproj` in Xcode (27.2 or later, iOS 26.1+ deployment target).
- If you edit `project.yml`, regenerate the Xcode project with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`xcodegen generate`).
- Launch with `-demo` (or tap **Try the Demo Library** on the sign-in screen) to run against the built-in public-domain demo library with no server required.
- CarPlay requires the `com.apple.developer.carplay-audio` entitlement; remove it from `SpokenShelf/SpokenShelf.entitlements` when signing a personal device build without that grant.

## Support

Have a question, bug report, or feature idea? Check the [Support & FAQ](support.md) page first, or open an issue on the [SpokenShelf issue tracker](https://github.com/mikeacjones/SpokenShelf/issues).

## Licence

SpokenShelf is released under the [MIT License](LICENSE). See [Licences & Credits](licenses.md) for optional font licences and colour theme attributions.
