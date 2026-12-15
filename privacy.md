---
title: SpokenShelf Privacy Policy
---

# SpokenShelf Privacy Policy

_Last updated: 15 December 2026_

SpokenShelf is an audiobook player for an Audiobookshelf server that you run
or have an account on. This policy says what the app keeps, where, and who it
talks to. The short version: **SpokenShelf collects no data.** Nothing you do
in the app is sent to the developer or to anyone else.

## Who the app talks to

SpokenShelf connects only to the server address you enter (and, if you add
one, that same server's local network address). It sends that server what it
needs to work: your sign-in, requests for your library and covers, audio
streams and downloads, your listening progress and listening sessions,
bookmarks and their notes, playlists and collections you make or change, and
any custom request headers you configure. What
your server does with that is governed by whoever runs the server, not by this
app.

If you sign in with single sign-on (OpenID), the sign-in page is your server's
identity provider, shown in Apple's secure web sign-in sheet.

The built-in demo library is part of the app and makes no network requests.

One exception, only when you use it: Fix Match. When you search for a book's
correct details, your server does the searching, and each result comes back
with the address of a cover picture at the source it came from (Audible or
Google Books, for example). To show those pictures the app loads them from
that address directly, so that source sees a request from your device for
each cover shown. Nothing about you or your library is sent with it. If you
never open Fix Match, the app contacts nothing but your server.

SpokenShelf has no servers of its own, no analytics, no advertising, no
tracking, no crash-reporting service, and no third-party SDKs.

## What the app stores on your iPhone or iPad

In the iOS or iPadOS Keychain, protected by your device passcode:

- the server address, and the optional local network address;
- your user name;
- the access and refresh tokens your server issues;
- your password, if you signed in with one, so the app can sign in again when
  the server's refresh token expires;
- any custom request headers you add (these often carry proxy credentials).

Signing out removes the tokens and the password.

In the app's own storage on the device:

- a cache of your library (titles, authors, series, collections, covers and
  book details) so the app opens without waiting for the network;
- your listening position and progress, saved on the device first and synced
  to your server, including listening done offline that has not been synced
  yet;
- your bookmarks, Up Next queue, and position history (the recent jumps that
  "Back to" lets you undo);
- your settings, such as skip intervals, playback speed and sleep timer;
- downloaded audiobooks. Downloads are excluded from iCloud and device
  backups.

A small summary of the book you are listening to is shared with the app's own
widgets and controls on the same device.

## What the app keeps in your iCloud

With "Sync Settings with iCloud" on in Settings (it is on unless you turn it
off), the app keeps a copy of your settings in your own iCloud account, in the
small key-value store Apple gives each app, so that your other devices signed
in to the same Apple Account have them too. That copy holds your settings and
themes, and the playback speed and voice boost you chose for individual books,
each stored against that book's identifier on your server. It does not hold
your server address, user name, password, tokens or custom headers, your
library, your listening position, or anything you downloaded.

Apple stores and carries this data under your Apple Account. The developer
cannot read it. Turning the setting off stops the app from sending or taking
changes; what is already in iCloud stays there until the app is removed from
your iCloud storage.

## What the app does with features of your iPhone or iPad

- **Transcribing a bookmark.** When you ask the app to transcribe a bookmark,
  it listens to about forty seconds of the downloaded book with the speech
  recognition built into iOS and iPadOS. That happens on your device; no audio or text
  is sent anywhere by the app. iOS or iPadOS may download a speech model for the book's
  language from Apple the first time. The text goes into the bookmark's note,
  which is saved to your server like any note.
- **Spotlight.** Your books are not in Spotlight unless you turn on "Show
  Books in Spotlight". When it is on, the app gives iOS or iPadOS each book's title,
  author, narrator and series so they can be found from the Home Screen.
  That index stays on your device, and turning the setting off or signing
  out removes it. The app adds no Siri phrases of its own.
- **Optional fonts.** The additional typefaces in Appearance are not installed
  with the app. When you first pick one, iOS or iPadOS downloads that typeface
  from Apple's App Store and keeps it on your device (excluded from backups).
  No third-party servers are contacted.

## Diagnostics

SpokenShelf receives Apple's MetricKit performance and crash summaries and
keeps them, with a short log of recent sync and download errors, on your
device. The log never holds tokens, addresses or user names. It leaves your
device only if you export it yourself from Settings and choose where to send
it.

If you have turned on "Share with App Developers" in iOS or iPadOS Settings, Apple may
share crash reports and usage data with the developer under Apple's own
privacy policy. SpokenShelf adds nothing to those reports.

## Your control

Everything the app stores is on your device or on your own server. Signing out
removes your credentials; deleting the app removes everything it stored on
the device. To delete data held by your server, use your server's own
settings or ask its administrator.

## Children

SpokenShelf does not knowingly collect information from anyone, including
children, because it collects no information at all.

## Changes and contact

If this policy changes, the new version will be published at this address
with a new date. Questions: see the [support page](support.html).
