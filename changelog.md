---
title: SpokenShelf Changelog
---

# Changelog

All notable user-facing changes to SpokenShelf.

## 1.3.3 — 21 December 2026

- **Library scrolling stability:** Kept the Library navigation title inline above the scope bar, fixing a rapid vertical oscillation near the top of Books, Series, Authors, and Lists after a light upward scroll.
- **Fix Match confidence ranking:** Display Audiobookshelf's match confidence percentage on Audible search results in Fix Match and rank results highest confidence first.
- **Hide ebook-only libraries:** Hide synced ebook-only libraries from the Library switcher until ebook support is added, and automatically fall back to an audiobook library if an ebook-only library was previously selected.

## 1.3.2 — 16 December 2026

- **Pull-to-refresh stability:** Fixed a crash when pulling to refresh Home while a library sync is already in progress (especially noticeable on slow or high-latency connections) by clearing the active sync handle inside the task before completion and coalescing queued full refreshes cleanly.
- **Home shelf cover artwork:** Kept book covers at a consistent full square size on Home shelves beside books with long titles, and capped shelf titles at two lines.

## 1.3.1 — 15 December 2026

- **Downloads reliability:** Verify finished downloads against the HTTP response's `Content-Length` / `Content-Range` total before falling back to cached server track metadata, so books whose audio files changed size on the server since the last scan complete cleanly instead of looping on a size mismatch.
- **Download safety & status:** Reject empty or non-audio 2xx responses (such as captive-portal HTML or proxy JSON pages), ignore `Content-Length` on compressed transfers, and surface retry reasons clearly in the Downloads list while a transfer is waiting or retrying.
- **iPhone Downloads sheet:** Present the Downloads list as a standard full-width sheet on compact widths instead of a toolbar-anchored popover, keeping Home's toolbar visible and avoiding Liquid Glass morph artifacts while keeping anchored popovers on iPad and wide canvases.
- **Automated download tests:** Added loopback HTTP integration tests covering the real background `URLSession` transport (stale metadata sizes, HTTP 206 pause/resume with token refresh, captive-portal rejection, truncation recovery, and multi-part byte-for-byte verification).

## 1.3.0 — 15 December 2026

- **iPad support:** SpokenShelf now runs natively on iPad in portrait and landscape, with wide layouts across Home, Library (including Series, Authors, and Lists), Book and Series pages, and the audio player.
- **Wide-canvas audio player:** In landscape, cover art sits beside playback controls while Chapters, Bookmarks, and Position History open in a trailing side panel that stays open as you browse; Speed and Sleep Timer open in anchored popovers.
- **Multitasking:** Works in Split View, Slide Over, and resizable windows, adapting cleanly between wide and compact sizes.
- **Keyboard shortcuts & Menu Bar:** Control playback, switch tabs, open the player and side panels, change speed, set a sleep timer, and add bookmarks from a hardware keyboard or the iPadOS Menu Bar, with pointer hover effects across controls and covers.
- **Large and extra-large Home Screen widgets:** See the current book and chapter, control playback, and jump straight to books in Up Next, Continue Listening, or upcoming chapters.
- **Settings & modals:** Sign In, Settings, Downloads, Genres and Tags, and lists adapt to wide screens with centred sheets and toolbar popovers, hiding iPhone-only Apple Watch, CarPlay, and Shake to Extend options on iPad.
- **Smaller and lighter:** A smaller app install that uses less memory and processing while you browse and listen. Literata, Atkinson Hyperlegible Next, Manrope, JetBrains Mono, and Iosevka Term are now On-Demand Resources that download the first time you choose them in Appearance.

## 1.2.3 — 6 December 2026

- **Sign-in & server setup:**
  - Add custom HTTP headers under **Advanced → Custom Headers** on the sign-in screen before signing in; configured headers are also sent during OpenID Connect sign-in.
  - Honour OpenID-only servers (hiding the username/password form), custom SSO button labels, and passwordless sign-in.
  - Re-resolve local network server addresses automatically on foreground and sync, and handle servers hosted behind subdirectory paths cleanly.
- **Playback & Now Playing:**
  - Deactivate the audio session cleanly when paused, finished, or interrupted so other apps and AirPods reclaim focus promptly.
  - Fall back automatically to server transcoding (HLS) when direct play fails.
  - Keep background auto-advance alive when transitioning between books with the screen locked, and surface asynchronous playback errors with a retry option.
  - Guard loading and slow seeks so skips and taps do not overwrite listening progress.
  - Refresh Now Playing chapter metadata after skips and track boundaries, and re-arm the automatic sleep timer when resuming from the lock screen, headphones, CarPlay, or an audio interruption.
- **Library, sync & downloads:**
  - Preserve unsynced offline listening progress and retarget pending downloads when a server's address changes.
  - Exclude ebook-only items from audiobook libraries, search results, and series progress.
  - Flag missing or unavailable server items instead of failing silently.
  - Stop repeated cover 404 requests for books without covers while refreshing cached covers when server artwork changes.
  - Handle paginated and partially malformed collections cleanly during sync.
  - Throttle multi-track downloads and batch download state persistence for smoother background transfers.
- **Home Screen widget:** Apply desaturated accented rendering so cover artwork looks clean in clear and tinted Home Screen modes.

## 1.2.2 — 6 December 2026

- **OpenID Connect (OIDC):** Switched the mobile sign-in redirect URI to `spokenshelf://oauth`. Server administrators using OIDC should add `spokenshelf://oauth` to their server's Allowed Mobile Redirect URIs.

## 1.2.1 — 6 December 2026

- **Bug fixes:** Moved audio session setup and teardown off the main thread to prevent playback and pause hangs.

## 1.2.0 — 4 December 2026

- **CarPlay:** Carry on with the book you were listening to, play your downloads, and browse your lists, series, and authors. Now Playing has speed, bookmarks, and chapters.
- **Genres and tags:** A book's page shows them, a tap lists their books, and Search finds books by them. Narrow the Library to several genres and tags at once. Accounts allowed to edit books can change a book's tags.
- **Apple Watch:** Download a book to the watch from its page, or add books and lists in Settings > Apple Watch. Covers show which books are on the watch. Playing on the watch alone now has speed, a sleep timer, and headphone controls.
- **Settings & Storage:** Settings opens on a short overview with a page for each group. In Storage, select several downloads and delete them together.
- **Bookmarks:** Transcribing a note in a book that isn't downloaded downloads it and fills in the note when the download finishes.
- **Fixes:**
  - Single sign-on (OpenID) now completes reliably.
  - Your place in a book no longer moves back after listening on another device, on a slow connection, or with a device clock that is off.
  - A stream the server dropped starts again automatically.
  - A server that answers every request with a server error (such as one down behind a reverse proxy) now shows as out of reach.
  - Downloads no longer take more room than their size, and watch storage uses the same units as iPhone Storage.

## 1.1.2 — 1 December 2026

- Check for the paired Apple Watch again each time the app returns to the foreground.

## 1.1.1 — 1 December 2026

- Apply the active theme to playlist rows, and indicate clearly when the paired Apple Watch does not have SpokenShelf installed.

## 1.1.0 — 1 December 2026

> Note for upgraders from 1.0: sign in again and re-download books; listening progress already on your server is kept.

- **Apple Watch:** Control the iPhone's player from your wrist, or download books to the watch and listen with the phone left behind. Send books from the iPhone, keep a playlist on the watch, and check the current book from the watch widget.
- **Playlists and collections:** Create and edit playlists and collections in the app, including while offline.
- **Bookmarks:** Dedicated bookmarks screen with on-device passage transcription for bookmark notes.
- **Multiple accounts:** Sign in to several accounts, on one server or many.
- **Live updates:** Listening done on another device, new books, and changed lists appear while the app is open.
- **Downloads:** Book covers show download progress filling in, and Home lists downloads under way with pause, resume, and cancel.
- **Sleep timer:** Stop after several chapters, with a chime and a short rewind.
- **Appearance & layout:** Thirty colour themes, nine typefaces, larger covers on Home, and a list view option wherever books are shown.
- **iCloud settings sync:** Keep settings, themes, and per-book speed and voice boost in sync across your devices through your own iCloud account (can be turned off in Settings).

## 1.0.0 — 28 November 2026

Initial release of SpokenShelf.

- Opens instantly to a locally cached library and resumes with one tap.
- Automatic background downloads for offline listening, with offline progress syncing.
- One-tap undo for any jump of more than a minute.
- Full control over lock-screen and headphone buttons, plus Player Lock.
- Sleep timer, bookmarks, Up Next queue, per-book speed, and voice boost.
- Twenty colour themes in light and dark, six typefaces, and a customisable Home screen.
- Siri and Shortcuts actions, Home Screen widget, and Control Center controls.
- Built-in public-domain demo library to try the app without a server.
