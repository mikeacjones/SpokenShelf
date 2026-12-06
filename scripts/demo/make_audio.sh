#!/bin/zsh
# Rebuilds the demo library's one audio clip from a public-domain LibriVox
# recording on archive.org (see SpokenShelf/Demo/SOURCES.md).
#
# The clip is cut by fetching a byte range of the 64 kbps MP3 (MP3 frames
# resynchronise, so a range is a clean cut to the nearest frame), then
# re-encoded with afconvert to mono HE-AAC at 16 kbps in an .m4a container:
# speech stays clear at that rate, and the file is a sixth of what the
# three 48 kbps clips it replaces weighed. Every demo book plays it; the
# two-file book plays it twice.
# The range starts at byte 1000 to skip the ID3 tag and the Xing header
# frame: the header gives the full recording's length, and afconvert would
# then reserve a sample table for an hour of audio (hundreds of KB of
# padding).
#
# Usage: scripts/demo/make_audio.sh   (run from the repository root)
set -euo pipefail

out="SpokenShelf/Demo/Fixtures/Audio"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pp="https://archive.org/download/pride_and_prejudice_librivox/prideandprejudice_01-03_austen_64kb.mp3"

# About 225 s of Pride and Prejudice, chapters 1-3.
curl -sfL -r 1000-1799999 -o "$work/pride.mp3" "$pp"

mkdir -p "$out"
afconvert -f m4af -d aach -c 1 -b 16000 -s 0 "$work/pride.mp3" "$out/demo-audio-pride-and-prejudice.m4a"

# The duration is copied into demo-catalog.json ("audio" section).
for f in "$out"/*.m4a; do
  print -r -- "$f: $(afinfo "$f" | awk '/estimated duration/ {print $3}') s, $(stat -f%z "$f") bytes"
done
