"""Build the bundled subsets of the variable font families.

Usage: python3 scripts/build_fonts.py <originals folder> <output folder>

Cuts Regular, Medium, SemiBold and Bold from each variable font, names
them as one family, and subsets them. Needs fontTools. See
SpokenShelf/Resources/Fonts/README.md for where the originals come from.
"""
import sys, os
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer
from fontTools import subset

src, out = sys.argv[1], sys.argv[2]
FAMILIES = [
    ("Literata-VF.ttf", "Literata", "Literata", {"opsz": 12}),
    ("AtkinsonHyperlegibleNext-VF.ttf", "Atkinson Hyperlegible Next", "AtkinsonHyperlegibleNext", {}),
    ("Manrope-VF.ttf", "Manrope", "Manrope", {}),
]
WEIGHTS = [("Regular", 400), ("Medium", 500), ("SemiBold", 600), ("Bold", 700)]
UNICODES = "U+0020-007E,U+00A0-024F,U+0370-03FF,U+0400-04FF,U+2000-206F,U+20A0-20BF,U+2190-2193,U+2212,U+2022,U+2026,U+00D7"

def set_name(font, name_id, value):
    name = font["name"]
    name.names = [n for n in name.names if n.nameID != name_id]
    if value is not None:
        name.setName(value, name_id, 3, 1, 0x409)
        name.setName(value, name_id, 1, 0, 0)

for file, family, ps, pinned in FAMILIES:
    for style, weight in WEIGHTS:
        vf = TTFont(os.path.join(src, file))
        font = instancer.instantiateVariableFont(vf, {"wght": weight, **pinned})
        ribbi = style in ("Regular", "Bold")
        set_name(font, 1, family if ribbi else f"{family} {style}")
        set_name(font, 2, style if ribbi else "Regular")
        set_name(font, 3, f"{ps}-{style};SpokenShelf subset")
        set_name(font, 4, family if style == "Regular" else f"{family} {style}")
        set_name(font, 6, f"{ps}-{style}")
        set_name(font, 16, None if ribbi else family)
        set_name(font, 17, None if ribbi else style)
        set_name(font, 25, None)
        font["OS/2"].usWeightClass = weight
        sel = font["OS/2"].fsSelection & ~0b1100001  # clear italic, bold, regular
        font["OS/2"].fsSelection = sel | (0x20 if style == "Bold" else 0x40)
        font["head"].macStyle = 1 if style == "Bold" else 0
        if "STAT" in font: del font["STAT"]
        tmp = os.path.join(out, f"{ps}-{style}.full.ttf")
        font.save(tmp)
        dst = os.path.join(out, f"{ps}-{style}.ttf")
        subset.main([tmp, f"--output-file={dst}", f"--unicodes={UNICODES}",
                     "--layout-features=kern,mark,mkmk,ccmp,locl,tnum,pnum,frac",
                     "--name-IDs=*", "--notdef-outline", "--no-hinting"])
        os.remove(tmp)
        check = TTFont(dst)
        print(dst.split("/")[-1], os.path.getsize(dst), check["name"].getDebugName(6), "|", check["name"].getDebugName(1), "|", check["name"].getDebugName(16), check["OS/2"].usWeightClass, len(check.getBestCmap()))
