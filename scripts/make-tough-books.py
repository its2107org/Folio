#!/usr/bin/env python3
"""Makes EPUBs that copy the messy ways real publisher files are built, to test Folio's page engine.
Usage: make-tough-books.py <folder>"""
import sys, zipfile, os, random

OUT = sys.argv[1] if len(sys.argv) > 1 else "testbooks"
os.makedirs(OUT, exist_ok=True)
random.seed(7)

WORDS = ("the tower rose above the plain and the men who climbed it carried bricks upon their backs for months "
         "before they reached the vault of heaven where the sun passed close enough to warm their faces "
         "Hillalum had spent his life in Elam and knew the city only as a buyer of copper ingots that travelled "
         "down the river on boats headed for the lower sea while merchants and miners walked beside caravans of "
         "loaded onagers along a dusty path leading down from the hills into the valley of the great river "
         "extraordinarily notwithstanding circumstantial incomprehensible responsibilities characteristically").split()

def para(n=None):
    n = n or random.randint(40, 110)
    w = [random.choice(WORDS) for _ in range(n)]
    out, i = [], 0
    while i < len(w):
        k = random.randint(6, 16)
        s = " ".join(w[i:i + k]).capitalize()
        out.append(s + random.choice([".", ".", ".", ",", ";", "?"]))
        i += k
    return " ".join(out).replace(",.", ".")

def paras(count):
    return "\n".join(f"<p>{para()}</p>" for _ in range(count))

CSS = """
html, body { height: 100%; }
body.book { margin: 5% !important; height: auto !important; -webkit-column-count: 1 !important; column-count: 1 !important; }
p { text-align: justify; text-indent: 1.2em; margin: 0; hyphens: none; -webkit-hyphens: none; adobe-hyphenate: none; word-spacing: 0.1em; }
p.noindent { text-indent: 0; }
.dropcap { float: left; font-size: 3.4em; line-height: 0.8; margin: 0.05em 0.08em 0 0; }
.dedication { margin-left: 30%; margin-top: 30%; text-align: center; text-indent: 2em; font-style: italic; }
.ch-title { font-size: 2em; margin: 3em 0 2em 0; text-align: left; font-weight: normal; }
.flexwrap { display: flex; flex-direction: column; min-height: 100vh; }
.abswrap { position: absolute; top: 0; left: 0; right: 0; }
.tablewrap { display: table; width: 100%; }
.tablewrap > div { display: table-cell; }
.fixedh { height: 100vh; overflow: hidden; }
.gridwrap { display: grid; grid-template-columns: 1fr; }
.centerblock { text-align: center; text-indent: 3em; padding-left: 4em; }
.break { text-align: center; margin: 2em 0; }
"""

def page(title, body, body_class="book"):
    return f"""<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="en" xml:lang="en">
<head><title>{title}</title><link rel="stylesheet" type="text/css" href="style.css"/></head>
<body class="{body_class}">
{body}
</body></html>"""

def chapter_body(title, wrap):
    inner = f'<h2 class="ch-title">{title}</h2>\n<p class="noindent"><span class="dropcap">W</span>{para(90)}</p>\n{paras(12)}\n<p class="break">—</p>\n{paras(14)}'
    if wrap == "flex": return f'<div class="flexwrap">{inner}</div>'
    if wrap == "abs": return f'<div class="abswrap">{inner}</div>'
    if wrap == "table": return f'<div class="tablewrap"><div>{inner}</div></div>'
    if wrap == "fixed": return f'<div class="fixedh">{inner}</div>'
    if wrap == "grid": return f'<div class="gridwrap"><section>{inner}</section></div>'
    if wrap == "inline": return f'<div style="height:100%;overflow:hidden;position:relative">{inner}</div>'
    return f'<section epub:type="chapter">{inner}</section>'

def make(name, title, wraps):
    files = {}
    files["OEBPS/style.css"] = CSS
    svg_cover = """<div><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" version="1.1" width="100%" height="100%" viewBox="0 0 600 900" preserveAspectRatio="xMidYMid meet"><rect width="600" height="900" fill="#234"/><text x="300" y="450" fill="#fff" font-size="60" text-anchor="middle">COVER</text></svg></div>"""
    files["OEBPS/cover.xhtml"] = page("Cover", svg_cover, "cover")
    files["OEBPS/title.xhtml"] = page("Title", f'<div class="flexwrap" style="justify-content:center;text-align:center"><h1>{title}</h1><p class="centerblock">A Test Author</p></div>')
    files["OEBPS/dedication.xhtml"] = page("Dedication", '<p class="dedication">In memory of<br/>Two Friends<br/>and<br/>A Third.</p>')
    chapters = []
    for i, w in enumerate(wraps):
        t = f"Chapter {i + 1}: {w.title()}"
        fn = f"ch{i + 1}.xhtml"
        files["OEBPS/" + fn] = page(t, chapter_body(t, w))
        chapters.append((fn, t))
    spine = ["cover.xhtml", "title.xhtml", "dedication.xhtml"] + [c[0] for c in chapters]
    manifest = "\n".join(f'<item id="i{k}" href="{f}" media-type="application/xhtml+xml"{" properties=\"svg\"" if f == "cover.xhtml" else ""}/>' for k, f in enumerate(spine))
    nav = "".join(f'<li><a href="{f}">{t}</a></li>' for f, t in chapters)
    files["OEBPS/nav.xhtml"] = page("Contents", f'<nav epub:type="toc"><ol><li><a href="dedication.xhtml">Dedication</a></li>{nav}</ol></nav><nav epub:type="landmarks" hidden=""><ol><li><a epub:type="cover" href="cover.xhtml">Cover</a></li><li><a epub:type="bodymatter" href="ch1.xhtml">Start</a></li></ol></nav>')
    files["OEBPS/content.opf"] = f"""<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">folio-{name}</dc:identifier><dc:title>{title}</dc:title><dc:creator>A Test Author</dc:creator><dc:language>en</dc:language><meta property="dcterms:modified">2026-12-09T00:00:00Z</meta></metadata>
<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="css" href="style.css" media-type="text/css"/>
{manifest}</manifest>
<spine>{"".join(f'<itemref idref="i{k}"/>' for k in range(len(spine)))}</spine></package>"""
    path = os.path.join(OUT, name)
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        for k, v in files.items():
            z.writestr(k, v, compress_type=zipfile.ZIP_DEFLATED)
    print("made", path)

make("0-tough-publisher.epub", "Tough Publisher Styles", ["plain", "flex", "abs", "table", "fixed", "grid", "inline"])
