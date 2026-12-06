# Demo library sources

Everything bundled for the demo library is either a public-domain recording
or was generated for this project. Nothing here is copyrighted material.

## Recording

The one recording is a LibriVox recording of a public-domain text. LibriVox
releases its recordings into the public domain, and archive.org lists the
item's licence as <http://creativecommons.org/licenses/publicdomain/>.

| Bundled file | Source | Reader as credited | Licence |
| --- | --- | --- | --- |
| `Fixtures/Audio/demo-audio-pride-and-prejudice.m4a` | *Pride and Prejudice* by Jane Austen, section 1 "Chapters 1-3", first ~225 s. <https://archive.org/details/pride_and_prejudice_librivox> (file `prideandprejudice_01-03_austen_64kb.mp3`) | Chris Goringe | Public domain |

The clip was cut and re-encoded (mono HE-AAC, 16 kbps) by
`scripts/demo/make_audio.sh`, which downloads a byte range of the 64 kbps MP3
and converts it with `afconvert`. Every book in the demo catalogue plays this
clip; *The Adventures of Sherlock Holmes* plays it twice, as a two-file book.
On every book but *Pride and Prejudice* the clip is from a different work, and
the chapter titles and narrator names on those books are demo data, not
credits.

## Cover art

No cover is bundled or downloaded. `DemoCovers.swift` draws each one when it
is first asked for: a colour field derived from a hash of the title, with the
title and author set in the system serif.

## Catalogue text

The titles in `Fixtures/demo-catalog.json` are public-domain works. The
descriptions were written for this project. Narrator names other than the
LibriVox readers credited above ("Hearthside Reader", "Quiet Lamp Readings",
"Northwind Narrator") are invented placeholders, as are the dates, progress
and bookmarks.
