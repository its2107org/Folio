#!/usr/bin/env python3
"""Makes an EPUB built the way ePubLibre books are (a very common source of real-world EPUBs):
EPUB 2, XHTML 1.1 with an external DTD, the "ePub base" stylesheets (reset + Spanish-commented style.css),
drop caps, small-caps section numbers, asterisk breaks, italic blocks and pictures. Public-domain-style
filler text. Usage: make-epublibre-book.py <folder>"""
import sys, zipfile, os, random, zlib, struct

OUT = sys.argv[1] if len(sys.argv) > 1 else "testbooks"
os.makedirs(OUT, exist_ok=True)
random.seed(11)
WORDS = ("a layer of ice it feels rough against my face but not cold I have got nothing to hold on to my gloves "
         "just keep sliding off it I can see people on top running around but they cannot do anything I am trying "
         "to pound the ice with my fists but my arms move in slow motion and my lungs must have burst the doctor "
         "said my mind had suppressed the rest now I remember it and it is the worst nightmare I have ever had "
         "neurological pharmaceutical comprehension extraordinarily notwithstanding").split()

def sentence():
    w = [random.choice(WORDS) for _ in range(random.randint(6, 22))]
    return " ".join(w).capitalize() + random.choice([".", ".", "?", ";", "—"])

def para(cls=""):
    c = f' class="{cls}"' if cls else ""
    return f"  <p{c}>{' '.join(sentence() for _ in range(random.randint(1, 7)))}</p>\n"

EPL = """address, blockquote, dd, div, dl, dt, h1, h2, h3, h4, h5, h6, hr, li, ol, p, pre, ul {
 font-size: 1em; font-style: inherit; font-weight: inherit; line-height: inherit; margin: 0; padding: 0; text-indent: 0; }
a, abbr, b, cite, em, i, small, span, strong, sub, sup { color: inherit; font-size: inherit; font-style: inherit; font-weight: inherit; text-decoration: none; vertical-align: baseline; }
body { border: 0; font-size: 1em; orphans: 2; padding: 0; widows: 2; font-style: normal; font-weight: normal; }
a, .normal { font-style: normal; font-weight: normal; text-decoration: none; }
img { max-width: 100%; max-height: 100%; }
i, em, cite, .cursiva, .cursiva p { font-style: italic; }
small, .versalita { font-size: 0.8em; }
.izquierda, .izquierda p { text-align: left; }
.centrado, .centrado p { text-align: center; text-indent: 0; }
.asangre, .asangre p { text-indent: 0; }
.bloque { page-break-inside: avoid; break-inside: avoid; }
abbr, .nosep { text-indent: 0; display: inline-block; }
hr { width: 0; margin: 0; height: 2.5em; border: none; background: none; }
h1, h2, h3, h4, h5, h6 { font-size: 1.2em; font-weight: bold; margin: 1em 0; text-align: center; }
h1, h2, h3, h4, h5, h6, dt, hr { page-break-inside: avoid; break-inside: avoid; page-break-after: avoid; break-after: avoid; }
h1, h2, h3, h4, h5, h6, .izquierda, .centrado { -webkit-hyphens: none; hyphens: none; }
p { text-align: justify; text-indent: 0; line-height: 125%; }
.cubierta { margin: 0; padding: 0; border: 0; font-size: 0; text-align: center; text-indent: 0; page-break-before: always; page-break-after: always; }
.cubierta img { width: auto; max-width: 100%; height: auto; max-height: 100%; }
.tautor, .ttitulo { margin: 0 20px; text-align: center; text-indent: 0; font-family: sans-serif; font-weight: bold; }
.ttitulo { font-size: 1.8em; color: black; }
.sinopsis { margin-top: 10%; }
.sinopsis p { margin: 0.5em 0; text-indent: 0; }
.info { margin: 10% 5% 0; font-size: 0.8em; width: 90%; }
.info p { text-align: left; text-indent: 0; margin: 0; }
"""
STYLE = """p { margin: 0; text-align: justify; text-indent: 1.5em; line-height: 125%; }
h1 { font-size: 1.5em; margin: 20% 0 2em; }
h2 { margin: 2em 0 1em; }
h2 { font-size: 1.4em; }
.dedicatoria { margin: 25% 3% 0 15%; text-align: center; }
.dedicatoria p { text-align: center; text-indent: 0; }
.salto10 { padding-top: 1em; }
.saltoinicio { margin-top: 25%; }
.ilustra { margin: 1em 0; text-align: center; text-indent: 0; display: block; }
h1 + p { text-indent: 0; }
span.capital { font-family: serif; float: left; font-size: 275%; font-weight: normal; height: 1em; line-height: 1.3em; margin: -0.17em 0.3% -0.21em 0; text-indent: 0; }
.asteriscos { font-size: 1.2em; padding: 1.5em 0 1em; text-align: center; text-indent: 0; }
"""

def png(w, h, rgb):
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")

def xhtml(title, body, body_class=None):
    bc = f' class="{body_class}"' if body_class else ""
    return f"""<?xml version="1.0" encoding="utf-8" standalone="no"?>
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN"
  "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">

<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en">
<head>
  <title>{title}</title>
  <link href="../Styles/epl.css" rel="stylesheet" type="text/css" />
  <link href="../Styles/style.css" rel="stylesheet" type="text/css" />
</head>

<body{bc}>
{body}
</body>
</html>"""

def story(title, sections):
    b = f'  <h1 class="normal izquierda">{title}</h1>\n\n'
    b += f'  <p><span class="capital">A</span> {sentence()} {sentence()} {sentence()}</p>\n'
    for k in range(sections):
        b += "".join(para() for _ in range(random.randint(6, 14)))
        r = k % 4
        if r == 0: b += '  <p class="asteriscos">—</p>\n'
        elif r == 1: b += f'  <h2 class="normal sigil_not_in_toc"><span class="versalita">{k}A</span></h2>\n' + para("asangre")
        elif r == 2: b += '  <div class="cursiva">\n' + "".join(para() for _ in range(3)) + '  </div>\n'
        else: b += '  <div class="ilustra"><img alt="Img" src="../Images/Img001.png" /></div>\n'
    return b

files = {
    "Styles/epl.css": EPL, "Styles/style.css": STYLE,
    "Text/cubierta.xhtml": xhtml("Cover", '  <div class="cubierta"><img alt="" src="../Images/cover.png" style="height: 100%; max-width: 100%;" /></div>'),
    "Text/sinopsis.xhtml": xhtml("Synopsis", '  <div class="sinopsis">\n' + para() + para() + '  </div>'),
    "Text/titulo.xhtml": xhtml("Title", '  <p class="tautor"><code class="sans">A. Test Author</code></p>\n  <h1 class="ttitulo"><strong class="sans">Library Style Stories</strong></h1>', "oscuro"),
    "Text/info.xhtml": xhtml("Info", '  <div class="info">\n' + para() + para() + '  </div>'),
    "Text/dedicatoria.xhtml": xhtml("Dedication", '  <div class="dedicatoria">\n    <p>For Marcia</p>\n  </div>'),
}
titles = ["Tower of Babylon", "Understand", "Division by Zero", "Story of Your Life", "Seventy-Two Letters"]
for i, t in enumerate(titles):
    files[f"Text/A_0{i + 1}.xhtml"] = xhtml(t, story(t, 6 + 4 * i))
spine = ["cubierta", "sinopsis", "titulo", "info", "dedicatoria"] + [f"A_0{i + 1}" for i in range(len(titles))]
manifest = "\n".join(f'    <item href="Text/{s}.xhtml" id="{s}.xhtml" media-type="application/xhtml+xml" />' for s in spine)
opf = f"""<?xml version="1.0" encoding="utf-8" standalone="yes"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookId" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
    <dc:identifier id="BookId" opf:scheme="UUID">urn:uuid:F0110000-2002-2016-0000-000000000001</dc:identifier>
    <dc:title>Library Style Stories</dc:title>
    <dc:creator opf:file-as="Author, A. Test" opf:role="aut">A. Test Author</dc:creator>
    <dc:language>en</dc:language>
    <dc:publisher>ePubLibre</dc:publisher>
    <meta name="cover" content="cover.png" />
  </metadata>
  <manifest>
    <item href="Images/cover.png" id="cover.png" media-type="image/png" />
    <item href="Images/Img001.png" id="Img001.png" media-type="image/png" />
    <item href="Styles/epl.css" id="epl.css" media-type="text/css" />
    <item href="Styles/style.css" id="style.css" media-type="text/css" />
    <item href="toc.ncx" id="ncx" media-type="application/x-dtbncx+xml" />
{manifest}
  </manifest>
  <spine toc="ncx">
{chr(10).join(f'    <itemref idref="{s}.xhtml" />' for s in spine)}
  </spine>
  <guide>
    <reference href="Text/cubierta.xhtml" title="Cover" type="cover" />
    <reference href="Text/sinopsis.xhtml" title="Text" type="text" />
  </guide>
</package>"""
nav = "".join(f'<navPoint id="n{i}" playOrder="{i + 1}"><navLabel><text>{t}</text></navLabel><content src="Text/A_0{i + 1}.xhtml"/></navPoint>' for i, t in enumerate(titles))
ncx = f'<?xml version="1.0" encoding="utf-8"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head><meta name="dtb:uid" content="x"/></head><docTitle><text>Library Style Stories</text></docTitle><navMap>{nav}</navMap></ncx>'
path = os.path.join(OUT, "0-library-style.epub")
with zipfile.ZipFile(path, "w") as z:
    z.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip", compress_type=zipfile.ZIP_STORED)
    z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
    z.writestr("META-INF/com.apple.ibooks.display-options.xml", '<?xml version="1.0" encoding="utf-8"?><display_options><platform name="*"><option name="specified-fonts">true</option></platform></display_options>')
    z.writestr("OEBPS/content.opf", opf)
    z.writestr("OEBPS/toc.ncx", ncx)
    z.writestr("OEBPS/Images/cover.png", png(60, 90, (40, 60, 90)))
    z.writestr("OEBPS/Images/Img001.png", png(120, 80, (120, 120, 120)))
    for k, v in files.items():
        z.writestr("OEBPS/" + k, v, compress_type=zipfile.ZIP_DEFLATED)
print("made", path)
