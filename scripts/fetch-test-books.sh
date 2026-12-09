#!/bin/bash
# Downloads free public-domain books in every format Folio reads, plus a few files it should refuse.
# Usage: scripts/fetch-test-books.sh <folder>
set -uo pipefail
SCRIPTS=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-testbooks}
mkdir -p "$OUT"
cd "$OUT"

get() { # url, file
  [ -s "$2" ] && { echo "have $2"; return 0; }
  sleep 3
  for i in 1 2 3 4 5 6; do
    if curl -fsSL --retry 2 -A "Mozilla/5.0 (folio-ci)" -o "$2" "$1" && [ -s "$2" ]; then echo "got $2 ($(wc -c <"$2") bytes)"; return 0; fi
    sleep $((i * 10))
  done
  echo "::warning::Couldn't download $1"
  rm -f "$2"
  return 1
}

# EPUB 3 with images, Kindle KF8 (AZW3), a long EPUB 2, and Kindle MOBI.
get https://www.gutenberg.org/ebooks/1661.epub3.images a-sherlock-holmes.epub
get https://www.gutenberg.org/ebooks/1661.kf8.images b-sherlock-holmes.azw3
get https://www.gutenberg.org/ebooks/2701.epub.noimages c-moby-dick.epub
get https://www.gutenberg.org/ebooks/84.kindle.images d-frankenstein.mobi
[ -f e-frankenstein-old.mobi ] || get https://www.gutenberg.org/ebooks/84.epub3.images frankenstein-source.epub

# Carefully made modern EPUBs (Standard Ebooks), styled like commercial books: dedications, epigraphs, title pages.
se_book() { # repo, file
  [ -s "$2" ] && { echo "have $2"; return 0; }
  rm -rf se-src && git clone -q --depth 1 "https://github.com/standardebooks/$1" se-src || { echo "::warning::Couldn't get $1"; return 1; }
  ( cd se-src/src && rm -f "../../$2" && zip -q -X -0 "../../$2" mimetype && zip -q -X -r -9 "../../$2" META-INF epub ) && echo "made $2"
  rm -rf se-src
}
se_book f-scott-fitzgerald_the-great-gatsby h-great-gatsby-se.epub
se_book jane-austen_persuasion i-persuasion-se.epub
rm -f h-persuasion-se.epub i-persuasion-se.azw3

# Old-style MOBI (the kind many older downloads are), made with Calibre if it's available.
CONVERT=/Applications/calibre.app/Contents/MacOS/ebook-convert
if [ -x "$CONVERT" ] && [ -f frankenstein-source.epub ]; then
  "$CONVERT" frankenstein-source.epub e-frankenstein-old.mobi --mobi-file-type old >/dev/null 2>&1 && echo "made e-frankenstein-old.mobi"
  "$CONVERT" frankenstein-source.epub f-frankenstein-calibre.azw3 >/dev/null 2>&1 && echo "made f-frankenstein-calibre.azw3"
fi
rm -f frankenstein-source.epub

# A short audiobook.
if command -v say >/dev/null; then
  say -o speech.aiff "Chapter one. It was a bright cold day in April, and the clocks were striking thirteen. This is a test of the audiobook player." \
    && afconvert speech.aiff -f m4af -d aac g-test-audiobook.m4b && echo "made g-test-audiobook.m4b"
  rm -f speech.aiff
fi

rm -f *.tmp
# Books built the messy ways publishers build them.
python3 "$SCRIPTS/make-tough-books.py" .
python3 "$SCRIPTS/make-epublibre-book.py" .
# Files that must be refused politely: a broken file, and a locked (DRM) book.
head -c 50000 /dev/urandom > z-expect-refuse-garbage.epub
if [ -f c-moby-dick.epub ] && [ ! -f z-expect-refuse-locked.epub ]; then
  python3 - <<'PY'
import zipfile, shutil
shutil.copy("c-moby-dick.epub", "z-expect-refuse-locked.epub")
with zipfile.ZipFile("z-expect-refuse-locked.epub", "a") as z:
    z.writestr("META-INF/encryption.xml", '<?xml version="1.0"?><encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#"><enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/><enc:CipherData><enc:CipherReference URI="OEBPS/chapter1.xhtml"/></enc:CipherData></enc:EncryptedData></encryption>')
PY
fi
ls -la
