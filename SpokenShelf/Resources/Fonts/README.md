# Optional fonts

All five families are licensed under the SIL Open Font License 1.1; the
per-family licence files stay here for repository readers and public releases,
while the app ships one shared `SpokenShelf/Resources/OFL-1.1.txt` and shows
each family's full licence in Settings, About, Licences. None declares a
Reserved Font Name, so the subsets keep their names.

The twenty `.ttf` files stay in this folder for screenshot and cover scripts
and are excluded from `SpokenShelf.app`. Instead, `scripts/pack_fonts.swift`
packs each family's four weights into one LZMA-compressed `.fontpack` under
`SpokenShelf/Resources/FontPacks/`, tagged for Apple On-Demand Resources
(`font-<choice>`) so the initial app download carries zero font bytes. On first
selection, `OnDemandFonts` fetches that family's pack from Apple, unpacks it
into `Application Support/Fonts/<choice>/` (excluded from backups), and
registers the four weights with CoreText.

| Family | Version | Source |
| --- | --- | --- |
| Literata | 3.103 | https://github.com/google/fonts/tree/main/ofl/literata (`Literata[opsz,wght].ttf`) |
| Atkinson Hyperlegible Next | 2.001 | https://github.com/google/fonts/tree/main/ofl/atkinsonhyperlegiblenext (`AtkinsonHyperlegibleNext[wght].ttf`) |
| Manrope | 4.505 | https://github.com/google/fonts/tree/main/ofl/manrope (`Manrope[wght].ttf`) |
| JetBrains Mono | 2.304 | https://github.com/JetBrains/JetBrainsMono/releases/tag/v2.304 (`fonts/ttf`) |
| Iosevka Term | 34.9.2 | https://github.com/be5invis/Iosevka/releases/tag/v34.9.2 (`PkgTTF-Unhinted-IosevkaTerm`) |

Four weights of each (Regular, Medium, SemiBold, Bold) are subsetted with
fontTools to Latin, Latin Extended-A and B, Greek, Cyrillic, general
punctuation, currency signs and a few arrows, which keeps the twenty files
to about 1.5 MB. Characters outside the subset fall back to the system
font. Ligature features are dropped: `->` in a title should stay two
characters.

Atkinson Hyperlegible Next has no Greek or Cyrillic of its own, so those
scripts fall back to the system font in that family. It is bundled for its
legibility for readers with low vision.

## Rebuilding

JetBrains Mono and Iosevka Term ship static files; to rebuild one from its
original:

```sh
python3 -m fontTools.subset Original.ttf --output-file=Subset.ttf \
  --unicodes="U+0020-007E,U+00A0-024F,U+0370-03FF,U+0400-04FF,U+2000-206F,U+20A0-20BF,U+2190-2193,U+2212,U+2022,U+2026,U+00D7" \
  --layout-features='kern,mark,mkmk,ccmp,locl,tnum,pnum,frac' \
  --name-IDs='*' --notdef-outline --no-hinting
```

Literata, Atkinson Hyperlegible Next and Manrope ship as variable fonts.
`scripts/build_fonts.py` cuts the four static weights from each (Literata
at its 12 pt optical size), names them as one family so iOS finds each
weight, and subsets them with the options above. Put the three variable
files in a folder as `Literata-VF.ttf`, `AtkinsonHyperlegibleNext-VF.ttf`
and `Manrope-VF.ttf`, then:

```sh
python3 scripts/build_fonts.py path/to/originals SpokenShelf/Resources/Fonts
swift scripts/pack_fonts.swift
```
