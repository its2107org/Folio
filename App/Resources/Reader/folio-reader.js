// Folio's page engine. Runs in its own isolated script world inside each chapter.
(function () {
  if (window.folio) return;
  const post = (msg) => { try { window.webkit.messageHandlers.folio.postMessage(msg); } catch (e) {} };
  const OPS = 'http://www.idpf.org/2007/ops';
  let settings = null;
  let styleEl = null;
  let layoutW = 0;

  function epubType(el) {
    if (!el || !el.getAttribute) return '';
    return (el.getAttributeNS && el.getAttributeNS(OPS, 'type')) || el.getAttribute('epub:type') || el.getAttribute('role') || '';
  }

  function css(s) {
    const m = s.margin, top = s.top, bottom = s.bottom, cols = s.columns;
    const W = Math.round(window.innerWidth || layoutW || 400), H = Math.round(window.innerHeight || 600);
    const font = s.font ? `font-family: ${s.font} !important;` : '';
    const line = s.publisher ? '' : `line-height: ${s.line} !important;`;
    const align = s.justify ? 'justify' : 'start';
    const hy = s.hyphenate ? 'auto' : 'manual';
    const stroke = s.bold ? '-webkit-text-stroke: 0.35px currentColor;' : '';
    return `
@font-face { font-family: 'Literata'; src: url('folio-app://fonts/Literata.ttf'); font-style: normal; font-weight: 200 900; }
@font-face { font-family: 'Literata'; src: url('folio-app://fonts/Literata-Italic.ttf'); font-style: italic; font-weight: 200 900; }
@font-face { font-family: 'EB Garamond'; src: url('folio-app://fonts/EBGaramond.ttf'); font-style: normal; font-weight: 400 800; }
@font-face { font-family: 'EB Garamond'; src: url('folio-app://fonts/EBGaramond-Italic.ttf'); font-style: italic; font-weight: 400 800; }
@font-face { font-family: 'Source Serif 4'; src: url('folio-app://fonts/SourceSerif4.ttf'); font-style: normal; font-weight: 200 900; }
@font-face { font-family: 'Source Serif 4'; src: url('folio-app://fonts/SourceSerif4-Italic.ttf'); font-style: italic; font-weight: 200 900; }
@font-face { font-family: 'Newsreader'; src: url('folio-app://fonts/Newsreader.ttf'); font-style: normal; font-weight: 200 800; }
@font-face { font-family: 'Newsreader'; src: url('folio-app://fonts/Newsreader-Italic.ttf'); font-style: italic; font-weight: 200 800; }
@font-face { font-family: 'Atkinson Hyperlegible Next'; src: url('folio-app://fonts/AtkinsonHyperlegibleNext.ttf'); font-style: normal; font-weight: 200 800; }
@font-face { font-family: 'Atkinson Hyperlegible Next'; src: url('folio-app://fonts/AtkinsonHyperlegibleNext-Italic.ttf'); font-style: italic; font-weight: 200 800; }
:root:root:root {
  -webkit-locale: "${s.lang || 'en'}";
  /* The page engine, as Readium and foliate-js do it: the root element is the column box, sized in exact
     pixels to the text area, so the book's own CSS (and viewport quirks) can't change how pages are cut. */
  margin: 0 !important; padding: 0 !important;
  width: ${W}px !important; min-width: 0 !important; max-width: none !important;
  height: ${H}px !important; min-height: 0 !important; max-height: none !important;
  box-sizing: border-box !important;
  columns: auto !important;
  /* Fixed column width, count from the root's width. (WebKit before iOS 27 makes no columns at all for
     "1 column, auto width".) Once laid out, the root is widened to hold every page (setPageCount), so the
     document is really that wide and the scroll view pages through it natively. */
  column-count: auto !important;
  column-width: ${W / cols}px !important;
  column-gap: 0 !important;
  column-fill: auto !important;
  column-rule: none !important;
  overflow: visible !important;
  position: static !important; display: block !important; float: none !important; transform: none !important;
  zoom: 1 !important;
  background: ${s.bg} !important;
  -webkit-text-size-adjust: none !important;
  font-size: ${s.size}px !important;
  writing-mode: horizontal-tb !important;
  overflow-anchor: none !important; /* never let the browser shift the page when text above changes size */
  -webkit-user-select: text;
  -webkit-touch-callout: none;
  -webkit-tap-highlight-color: transparent;
}
:root:root:root > body {
  margin: 0 !important;
  padding: ${top}px ${m}px ${bottom}px ${m}px !important;
  box-sizing: border-box !important;
  width: auto !important; min-width: 0 !important; max-width: none !important;
  height: auto !important; min-height: 0 !important; max-height: none !important;
  columns: auto !important; column-count: auto !important; column-width: auto !important;
  overflow: visible !important;
  overflow-anchor: none !important;
  position: static !important;
  display: block !important; float: none !important; transform: none !important; zoom: 1 !important;
  background: transparent !important;
  color: ${s.fg} !important;
  font-size: 1rem !important;
  font-kerning: normal;
  font-variant-ligatures: common-ligatures;
  font-optical-sizing: auto;
  text-rendering: optimizeLegibility;
  hanging-punctuation: first last;
  ${stroke}
}
body * { color: inherit !important; background-color: transparent !important; border-color: ${s.secondary} !important; }
body, p, div, li, blockquote, dd, dt, td, th, span, a, em, i, b, strong, cite, small, sup, sub, h1, h2, h3, h4, h5, h6, section, article, aside, figcaption, label { ${font} }
code, pre, kbd, samp, tt, code *, pre * { font-family: ui-monospace, Menlo, monospace !important; }
p, li, blockquote, dd, dt, div, td { ${line} }
html body p { text-align: ${align}; }
:root:root body :is(p, li, blockquote, dd, dt, div, td, span) { hyphens: ${hy} !important; -webkit-hyphens: ${hy} !important; word-spacing: normal !important; letter-spacing: normal; }
p, li, blockquote, dd { text-wrap: pretty; widows: 2; orphans: 2; overflow-wrap: break-word; }
:root:root body :is(div, section, article, main, aside, header, footer, nav, figure) { max-height: none !important; }
:root:root body :is(section, article, main, div)[style*="vh"], :root:root body :is(section, article, main, div) { min-height: 0 !important; }
html.folio-flat body :is(div, section, article, main, aside, header, footer, nav, figure, table, tbody, thead, tr, td, th, center, blockquote, ul, ol, dl) {
  display: block !important; position: static !important; float: none !important; height: auto !important;
  min-height: 0 !important; max-height: none !important; overflow: visible !important; transform: none !important;
  column-count: auto !important; columns: auto !important; width: auto !important; max-width: 100% !important;
}
/* No big empty band at the top of a chapter: the book's own top spacing is kept small. */
:root:root body > :first-child, :root:root body > :first-child > :first-child, :root:root body > :first-child > :first-child > :first-child { margin-top: 0 !important; padding-top: 0 !important; }
:root:root body :is(h1, h2, h3) { margin-top: min(1.2em, 28px) !important; padding-top: 0 !important; }
h1, h2, h3, h4, h5, h6 { text-wrap: balance; break-after: avoid; line-height: 1.25 !important; hyphens: manual; -webkit-hyphens: manual; }
a, a * { color: ${s.link} !important; text-decoration: none !important; }
img, svg, video, canvas {
  max-width: 100% !important;
  max-height: ${H - top - bottom - 8}px !important;
  object-fit: contain;
  break-inside: avoid;
  ${s.dark ? 'filter: brightness(0.82) contrast(1.05);' : ''}
}
img { height: auto !important; }
svg { height: auto; display: block; margin-left: auto; margin-right: auto; }
table { max-width: 100% !important; break-inside: auto; }
pre { white-space: pre-wrap !important; }
figure, blockquote, pre, table, tr { max-width: 100% !important; }
figure { break-inside: avoid; }
::selection { background: ${s.selection}; }
mark.folio-hl { background: ${s.hlYellow} !important; color: inherit !important; border-radius: 2px; }
mark.folio-hl.green { background: ${s.hlGreen} !important; }
mark.folio-hl.blue { background: ${s.hlBlue} !important; }
mark.folio-hl.pink { background: ${s.hlPink} !important; }
mark.folio-find { background: ${s.find} !important; color: inherit !important; border-radius: 2px; transition: background 1.2s ease; }
*[style*="position: fixed"], *[style*="position:fixed"] { position: static !important; }
`;
  }

  function applyStyle(s) {
    settings = s;
    if (!styleEl) {
      styleEl = document.createElement('style');
      styleEl.id = 'folio-style';
    }
    styleEl.textContent = css(s);
    // Last in <head> wins over the book's own styles.
    (document.head || document.documentElement).appendChild(styleEl);
    // Hyphenation needs the language; XHTML books only count xml:lang, so set both, on html and body.
    const lang = document.documentElement.getAttribute('lang') || document.documentElement.getAttributeNS('http://www.w3.org/XML/1998/namespace', 'lang') || s.lang || 'en';
    for (const el of [document.documentElement, document.body]) {
      if (!el) continue;
      el.setAttribute('lang', lang);
      try { el.setAttributeNS('http://www.w3.org/XML/1998/namespace', 'xml:lang', lang); } catch (e) {}
    }
    if (s.publisher) {
      // Keep the book's own typeface, but still our colours and pagination.
    }
  }

  function screens() {
    const w = window.innerWidth || layoutW || 1;
    const sw = Math.max(document.documentElement.scrollWidth, document.body ? document.body.scrollWidth : 0);
    return Math.max(1, Math.ceil((sw - 2) / w));
  }

  // A place in the text, as "path:offset", e.g. "4/1/0:120".
  function pathOf(node) {
    const parts = [];
    let n = node;
    while (n && n !== document.body) {
      const p = n.parentNode;
      if (!p) return null;
      parts.unshift(Array.prototype.indexOf.call(p.childNodes, n));
      n = p;
    }
    return n === document.body ? parts.join('/') : null;
  }

  function nodeAt(path) {
    let n = document.body;
    if (!path) return n;
    for (const i of path.split('/')) {
      const k = parseInt(i, 10);
      if (!n || !n.childNodes || isNaN(k) || k >= n.childNodes.length) return null;
      n = n.childNodes[k];
    }
    return n;
  }

  function anchorAt(x, y) {
    const r = document.caretRangeFromPoint ? document.caretRangeFromPoint(x, y) : null;
    if (!r) return null;
    const p = pathOf(r.startContainer);
    return p === null ? null : p + ':' + r.startOffset;
  }

  function currentAnchor() {
    const s = settings || { margin: 20, top: 40 };
    const xs = [s.margin + 4, s.margin + 30, window.innerWidth / 4];
    const ys = [s.top + 6, s.top + 30, s.top + 70, window.innerHeight / 3, window.innerHeight / 2];
    for (const y of ys) for (const x of xs) {
      const a = anchorAt(x, y);
      if (a) return a;
    }
    return null;
  }

  function rangeFor(anchor) {
    if (!anchor) return null;
    const i = anchor.lastIndexOf(':');
    const node = nodeAt(anchor.slice(0, i));
    if (!node) return null;
    const off = parseInt(anchor.slice(i + 1), 10) || 0;
    const r = document.createRange();
    try {
      const max = node.nodeType === 3 ? node.length : node.childNodes.length;
      r.setStart(node, Math.min(off, max));
      r.collapse(true);
    } catch (e) { return null; }
    return r;
  }

  function screenOfRect(rect) {
    const w = window.innerWidth;
    const x = rect.left + window.scrollX + 1;
    return Math.max(0, Math.min(screens() - 1, Math.floor(x / w)));
  }

  function screenForRange(r) {
    if (!r) return null;
    let rects = r.getClientRects();
    if (!rects.length) {
      const n = r.startContainer.nodeType === 1 ? (r.startContainer.childNodes[r.startOffset] || r.startContainer) : r.startContainer.parentElement;
      if (n && n.getBoundingClientRect) return screenOfRect(n.getBoundingClientRect());
      return null;
    }
    return screenOfRect(rects[0]);
  }

  function screenForElementId(id) {
    const el = document.getElementById(id) || document.getElementsByName(id)[0];
    if (!el) return null;
    let rect = el.getBoundingClientRect();
    if (rect.width === 0 && rect.height === 0) {
      // Empty anchors: use the next thing with a size.
      let n = el;
      while (n && (rect.width === 0 && rect.height === 0)) {
        n = n.nextElementSibling || (n.parentElement && n.parentElement.nextElementSibling);
        if (!n) break;
        rect = n.getBoundingClientRect();
      }
    }
    return screenOfRect(rect);
  }

  function ready(cb) {
    const go = () => {
      const fontsReady = document.fonts && document.fonts.ready ? document.fonts.ready : Promise.resolve();
      const imgs = Array.from(document.images).filter(i => !i.complete).map(i => new Promise(res => { i.onload = i.onerror = res; }));
      Promise.race([Promise.all([fontsReady, ...imgs]), new Promise(res => setTimeout(res, 1500))]).then(() => {
        requestAnimationFrame(() => requestAnimationFrame(cb));
      });
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', go, { once: true }); else go();
  }

  // Taps and links.
  document.addEventListener('click', (e) => {
    const a = e.target.closest ? e.target.closest('a[href]') : null;
    if (a) {
      e.preventDefault();
      e.stopPropagation();
      const href = a.getAttribute('href');
      const type = epubType(a);
      let note = null;
      const linkText = (a.textContent || '').trim();
      const looksLikeNote = /noteref/.test(type) || (linkText.length <= 4 && (a.closest('sup') || /^\[?\*?[0-9ivx*†‡§]+\]?$/i.test(linkText)));
      if (href && href.startsWith('#') && looksLikeNote) {
        const target = document.getElementById(href.slice(1));
        if (target) {
          const holder = target.closest('aside, li, p, div, section') || target;
          note = (holder.innerText || holder.textContent || '').trim().slice(0, 3000);
        }
      }
      post({ type: 'link', href, note, looksLikeNote: !!looksLikeNote, external: /^(https?|mailto):/i.test(href || '') });
      return;
    }
    const sel = window.getSelection();
    if (sel && !sel.isCollapsed) return;
    post({ type: 'tap', x: e.clientX / window.innerWidth, y: e.clientY / window.innerHeight });
  }, true);

  document.addEventListener('selectionchange', () => {
    const sel = window.getSelection();
    post({ type: 'selection', active: !!(sel && !sel.isCollapsed && sel.toString().trim().length) });
  });

  function unwrapMarks(cls) {
    document.querySelectorAll('mark.' + cls).forEach(m => {
      const p = m.parentNode;
      while (m.firstChild) p.insertBefore(m.firstChild, m);
      p.removeChild(m);
      p.normalize();
    });
  }

  // Wraps a range in <mark> elements, one per text node it touches.
  function markRange(range, cls, data) {
    const walker = document.createTreeWalker(range.commonAncestorContainer.nodeType === 1 ? range.commonAncestorContainer : range.commonAncestorContainer.parentNode, NodeFilter.SHOW_TEXT);
    const nodes = [];
    while (walker.nextNode()) { if (range.intersectsNode(walker.currentNode)) nodes.push(walker.currentNode); }
    if (range.startContainer.nodeType === 3 && !nodes.includes(range.startContainer)) nodes.unshift(range.startContainer);
    const marks = [];
    nodes.forEach(n => {
      let s = 0, e = n.length;
      if (n === range.startContainer) s = range.startOffset;
      if (n === range.endContainer) e = range.endOffset;
      if (e <= s || !n.parentNode) return;
      const r = document.createRange();
      r.setStart(n, s); r.setEnd(n, e);
      const m = document.createElement('mark');
      m.className = cls;
      if (data) m.dataset.id = data;
      try { r.surroundContents(m); marks.push(m); } catch (err) {}
    });
    return marks;
  }

  // Text that runs below the page instead of onto the next one.
  function overflowsPage() {
    const s = settings || { bottom: 40 };
    const limit = window.innerHeight - s.bottom + 3;
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    let n, count = 0;
    while ((n = walker.nextNode())) {
      if (!n.nodeValue.trim()) continue;
      if (++count % 7 !== 0 && count > 40) continue; // sample long chapters
      const r = document.createRange(); r.selectNodeContents(n);
      for (const rect of r.getClientRects()) if (rect.height > 0 && rect.bottom > limit) return true;
    }
    return false;
  }

  // Centred lines shouldn't be pushed sideways by indents or one-sided margins.
  function fixCentring() {
    for (const el of document.body.querySelectorAll('p, div, h1, h2, h3, h4, h5, h6, blockquote, section, header')) {
      const cs = getComputedStyle(el);
      if (cs.textAlign !== 'center' && cs.textAlign !== '-webkit-center') continue;
      if (parseFloat(cs.textIndent) !== 0) el.style.setProperty('text-indent', '0', 'important');
      const ml = parseFloat(cs.marginLeft) || 0, mr = parseFloat(cs.marginRight) || 0;
      if (Math.abs(ml - mr) > 2) {
        const m = Math.min(ml, mr) + 'px';
        el.style.setProperty('margin-left', m, 'important');
        el.style.setProperty('margin-right', m, 'important');
      }
      const pl = parseFloat(cs.paddingLeft) || 0, pr = parseFloat(cs.paddingRight) || 0;
      if (Math.abs(pl - pr) > 2) {
        const p = Math.min(pl, pr) + 'px';
        el.style.setProperty('padding-left', p, 'important');
        el.style.setProperty('padding-right', p, 'important');
      }
    }
  }

  // Make the root exactly as wide as all its pages.
  function setPageCount(n) {
    document.documentElement.style.setProperty('width', (n * Math.round(window.innerWidth || layoutW)) + 'px', 'important');
  }
  function measure() {
    document.documentElement.style.removeProperty('width');
    const n = screens();
    setPageCount(n);
    return n;
  }

  let fixLevel = 0;
  function settle() {
    const root = document.documentElement;
    root.style.removeProperty('width');
    fixCentring();
    if (overflowsPage()) {
      root.classList.add('folio-flat');
      fixLevel = Math.max(fixLevel, 1);
      if (overflowsPage()) {
        // Last resort: drop the book's own styling so the text always pages properly.
        for (const sheet of Array.from(document.styleSheets)) {
          if (sheet.ownerNode && sheet.ownerNode.id !== 'folio-style') sheet.disabled = true;
        }
        for (const el of document.body.querySelectorAll('[style]')) {
          if (!el.closest('svg')) el.removeAttribute('style');
        }
        fixCentring();
        fixLevel = 2;
      }
    }
    const n = measure();
    watchGrowth(n);
    return { screens: n, width: window.innerWidth, height: window.innerHeight, fix: fixLevel, overflow: overflowsPage(), hyphens: hyphenCheck() };
  }

  // A chapter can grow after it's laid out (a late picture or font). Keep the page count and scroll area right.
  let growthTimer = null;
  function watchGrowth(n) {
    if (growthTimer) clearInterval(growthTimer);
    let known = n, ticks = 0;
    const check = () => {
      const now = screens();
      if (now > known) {
        known = now;
        setPageCount(now);
        post({ type: 'reflow', screens: now });
      }
    };
    growthTimer = setInterval(() => { check(); if (++ticks > 30) clearInterval(growthTimer); }, 400);
    for (const img of document.images) if (!img.complete) img.addEventListener('load', check, { once: true });
    if (document.fonts) document.fonts.addEventListener('loadingdone', check);
  }

  // Whether long words in this chapter's paragraphs can actually be hyphenated.
  function hyphenCheck() {
    const p = Array.from(document.body.querySelectorAll('p')).find(x => (x.textContent || '').length > 200);
    if (!p) return 'none';
    const probe = document.createElement('span');
    probe.textContent = 'incomprehensibilities';
    probe.style.cssText = 'display:block;width:4em;position:absolute;visibility:hidden;left:-9999px;top:0;';
    p.appendChild(probe);
    const lines = Math.round(probe.getBoundingClientRect().height / (parseFloat(getComputedStyle(probe).lineHeight) || 20));
    p.removeChild(probe);
    return lines >= 2 ? 'yes' : 'no';
  }

  function whenSized(cb) {
    let tries = 0;
    const check = () => {
      if ((window.innerHeight > 200 && window.innerWidth > 200) || tries++ > 60) cb(); else setTimeout(check, 16);
    };
    check();
  }

  window.folio = {
    setup(s) {
      return new Promise(res => whenSized(() => {
        layoutW = window.innerWidth;
        applyStyle(s);
        ready(() => res(settle()));
      }));
    },
    relayout(s) {
      applyStyle(s);
      if (fixLevel >= 1) document.documentElement.classList.add('folio-flat');
      return new Promise(res => ready(() => res(settle())));
    },
    screens,
    // What WebKit actually did with the page box (for the self-test report).
    diag() {
      const r = document.documentElement, b = document.body, cs = getComputedStyle(r), bs = b ? getComputedStyle(b) : {};
      const sheets = Array.from(document.styleSheets).map(x => (x.ownerNode && x.ownerNode.id || (x.href || '').split('/').pop() || 'inline') + (x.disabled ? '(off)' : '')).join(',');
      return `inner ${innerWidth}x${innerHeight} vv ${window.visualViewport ? Math.round(visualViewport.width) + 'x' + Math.round(visualViewport.height) : '-'} ` +
        `root ${r.tagName} ns ${r.namespaceURI} type ${document.contentType} cols ${cs.columnCount}/${cs.columnWidth} h ${cs.height} w ${cs.width} ov ${cs.overflow} ` +
        `rootSW ${r.scrollWidth} rootSH ${r.scrollHeight} body ${bs.display} h ${bs.height} cols ${bs.columnCount} SW ${b && b.scrollWidth} SH ${b && b.scrollHeight} ` +
        `fix ${fixLevel} styleIn ${styleEl && styleEl.parentNode ? styleEl.parentNode.tagName : 'none'} sheets ${sheets}`;
    },
    // Every line of text in the chapter, checked against its page: nothing below the text area (where the
    // page number sits), above the top, or straddling two pages. Used by the self-test on every page.
    layoutProblems() {
      const st = settings || { top: 40, bottom: 40 };
      const w = window.innerWidth, h = window.innerHeight;
      const bottomLimit = h - st.bottom + 3, topLimit = -6;
      const sx = window.scrollX;
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      let n, bad = 0, lines = 0; const samples = [];
      while ((n = walker.nextNode())) {
        if (!n.nodeValue.trim()) continue;
        const r = document.createRange(); r.selectNodeContents(n);
        for (const rect of r.getClientRects()) {
          if (rect.height <= 0 || rect.width <= 0) continue;
          if (rect.right + sx <= 0 || rect.bottom <= 0 && rect.top < -h) continue; // deliberately hidden off-screen (e.g. a title shown as a picture)
          lines++;
          const left = rect.left + sx, right = rect.right + sx;
          const page = Math.floor((left + 1) / w);
          const straddles = right > (page + 1) * w + 2;
          if (rect.bottom > bottomLimit || rect.top < topLimit || straddles) {
            bad++;
            if (samples.length < 3) samples.push(`page ${page + 1}: "${n.nodeValue.trim().slice(0, 40)}" top ${Math.round(rect.top)} bottom ${Math.round(rect.bottom)} limit ${Math.round(bottomLimit)}${straddles ? ' straddles' : ''}`);
          }
        }
      }
      return { bad, lines, screens: screens(), samples };
    },
    currentAnchor,
    anchorAtScreen(k) {
      return currentAnchor();
    },
    screenForAnchor(a) { return screenForRange(rangeFor(a)); },
    screenForId(id) { return screenForElementId(id); },
    selection() {
      const sel = window.getSelection();
      if (!sel || sel.isCollapsed || !sel.rangeCount) return null;
      const r = sel.getRangeAt(0);
      const sp = pathOf(r.startContainer), ep = pathOf(r.endContainer);
      const rect = r.getBoundingClientRect();
      // Some words before and after, for context.
      let before = '', after = '';
      try {
        const pre = document.createRange(); pre.setStart(document.body, 0); pre.setEnd(r.startContainer, r.startOffset);
        before = pre.toString().slice(-400);
        const post2 = document.createRange(); post2.setStart(r.endContainer, r.endOffset); post2.setEnd(document.body, document.body.childNodes.length);
        after = post2.toString().slice(0, 400);
      } catch (e) {}
      return { text: sel.toString(), start: sp === null ? null : sp + ':' + r.startOffset, end: ep === null ? null : ep + ':' + r.endOffset,
               x: rect.left, y: rect.top, w: rect.width, h: rect.height, before, after };
    },
    clearSelection() { const s = window.getSelection(); if (s) s.removeAllRanges(); },
    highlights(list) {
      unwrapMarks('folio-hl');
      for (const h of list) {
        const a = rangeFor(h.start), b = rangeFor(h.end);
        if (!a || !b) continue;
        const r = document.createRange();
        try { r.setStart(a.startContainer, a.startOffset); r.setEnd(b.startContainer, b.startOffset); } catch (e) { continue; }
        markRange(r, 'folio-hl ' + (h.colour || 'yellow'), h.id);
      }
      return true;
    },
    // Finds the n-th occurrence of some text (case-insensitive), marks it, and returns its screen.
    find(query, nth) {
      unwrapMarks('folio-find');
      if (!query) return null;
      const q = query.toLowerCase();
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      let count = 0;
      while (walker.nextNode()) {
        const n = walker.currentNode;
        const t = n.data.toLowerCase();
        let i = t.indexOf(q);
        while (i >= 0) {
          if (count === nth) {
            const r = document.createRange();
            r.setStart(n, i); r.setEnd(n, i + q.length);
            const screen = screenForRange(r);
            const marks = markRange(r, 'folio-find');
            setTimeout(() => marks.forEach(m => { m.style.background = 'transparent'; }), 2200);
            setTimeout(() => unwrapMarks('folio-find'), 3600);
            return screen;
          }
          count++;
          i = t.indexOf(q, i + q.length);
        }
      }
      return null;
    },
    // The visible text on a screen (for "what's on this page").
    textOfScreen(k) {
      const w = window.innerWidth;
      const left = k * w, right = left + w;
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      let out = '';
      const r = document.createRange();
      while (walker.nextNode()) {
        const n = walker.currentNode;
        if (!n.data.trim()) continue;
        r.selectNodeContents(n);
        const rects = r.getClientRects();
        if (!rects.length) continue;
        const x = rects[0].left + window.scrollX;
        if (x >= left - 2 && x < right) out += n.data;
        else if (x >= right) break;
      }
      return out.replace(/\s+/g, ' ').trim();
    },
    noteText(id) {
      const el = document.getElementById(id);
      if (!el) return null;
      const holder = el.closest('aside, li, p, div, section') || el;
      return (holder.innerText || holder.textContent || '').trim().slice(0, 3000);
    }
  };
  post({ type: 'loaded' });
})();
