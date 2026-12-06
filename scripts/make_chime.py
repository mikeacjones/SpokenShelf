#!/usr/bin/env python3
"""Generates the sleep timer's chime: two soft bell notes that die away.

Made for this project from sine waves, so there is nothing to license.
Writes SpokenShelf/Resources/Sounds/sleep-chime.m4a (needs macOS afconvert).

    python3 scripts/make_chime.py
"""
import math, os, struct, subprocess, tempfile, wave

RATE = 44100
LENGTH = 2.2
NOTES = [(659.25, 0.0), (493.88, 0.28)]  # E5 then B4, the second a moment later
PEAK = 0.32                               # quiet: it follows a fade to silence

def sample(t):
    value = 0.0
    for freq, start in NOTES:
        local = t - start
        if local < 0:
            continue
        attack = min(local / 0.012, 1.0)
        decay = math.exp(-local * 2.6)
        # A fundamental with two faint overtones reads as a bell, not a beep.
        tone = math.sin(2 * math.pi * freq * local) + 0.28 * math.sin(2 * math.pi * freq * 2.01 * local) * math.exp(-local * 4) \
            + 0.10 * math.sin(2 * math.pi * freq * 3.02 * local) * math.exp(-local * 7)
        value += attack * decay * tone
    fade_out = min((LENGTH - t) / 0.15, 1.0)
    return value / len(NOTES) * PEAK * fade_out

def main():
    here = os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(here, "..", "SpokenShelf", "Resources", "Sounds", "sleep-chime.m4a")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
        path = tmp.name
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        frames = bytearray()
        for i in range(int(RATE * LENGTH)):
            frames += struct.pack("<h", int(max(-1.0, min(1.0, sample(i / RATE))) * 32767))
        w.writeframes(bytes(frames))
    subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", "-b", "96000", path, out], check=True)
    os.remove(path)
    print("wrote", os.path.normpath(out))

if __name__ == "__main__":
    main()
