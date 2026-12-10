#!/usr/bin/env python3
"""Runs Folio's offline reading-assistant steps with an open model on a Mac (MLX), to compare with Apple's
built-in model on the same questions. It mirrors App/AI/BookAssistant.swift's on-device path: notes on the
story so far in 6,500-character pieces, combined, then the catch-up as three small asks, "who is" lookups
and questions.

Usage: python3 ai-compare.py --model mlx-community/Qwen3.5-4B-4bit --plan plan.json --out results.json
The plan is the same as the app's aitest-plan.json, with "file" pointing at an EPUB on disk.
"""
import argparse, html, json, re, sys, time, zipfile, posixpath
from html.parser import HTMLParser

CHUNK = 6500

# ---------- the book ----------

class Text(HTMLParser):
    BLOCK = {"p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "br", "blockquote", "section", "tr"}
    def __init__(self):
        super().__init__(); self.out = []; self.skip = 0
    def handle_starttag(self, tag, a):
        if tag in ("script", "style", "head"): self.skip += 1
        if tag in self.BLOCK: self.out.append("\n")
    def handle_endtag(self, tag):
        if tag in ("script", "style", "head"): self.skip -= 1
        if tag in self.BLOCK: self.out.append("\n")
    def handle_data(self, d):
        if not self.skip: self.out.append(d)
    def text(self):
        t = "".join(self.out)
        t = re.sub(r"[ \t\r\f\v]+", " ", t)
        return "\n".join(l.strip() for l in t.split("\n") if l.strip())

def load_epub(path):
    z = zipfile.ZipFile(path)
    container = z.read("META-INF/container.xml").decode("utf-8", "ignore")
    opf_path = re.search(r'full-path="([^"]+)"', container).group(1)
    opf = z.read(opf_path).decode("utf-8", "ignore")
    base = posixpath.dirname(opf_path)
    def meta(tag):
        m = re.search(r"<dc:%s[^>]*>(.*?)</dc:%s>" % (tag, tag), opf, re.S)
        return html.unescape(re.sub("<[^>]+>", "", m.group(1))).strip() if m else ""
    items = {m.group(1): m.group(2) for m in re.finditer(r'<item\b[^>]*\bid="([^"]+)"[^>]*\bhref="([^"]+)"', opf)}
    items.update({m.group(2): m.group(1) for m in re.finditer(r'<item\b[^>]*\bhref="([^"]+)"[^>]*\bid="([^"]+)"', opf)})
    spine = [items[i] for i in re.findall(r'<itemref\b[^>]*\bidref="([^"]+)"', opf) if i in items]
    chapters = []
    for href in spine:
        p = posixpath.normpath(posixpath.join(base, href))
        try: raw = z.read(p).decode("utf-8", "ignore")
        except KeyError: continue
        t = Text(); t.feed(raw)
        title = re.search(r"<h[12][^>]*>(.*?)</h[12]>", raw, re.S)
        title = html.unescape(re.sub("<[^>]+>", "", title.group(1))).strip() if title else ""
        chapters.append({"href": href, "title": title, "text": t.text()})
    return {"title": meta("title"), "author": meta("creator"), "summary": meta("description"), "chapters": chapters}

def is_collection(book):
    title = book["title"].lower(); about = book["summary"].lower()
    if any(w in title for w in ["stories", "essays", "tales", "collected", "anthology", "selected", "short fiction", "novellas", "relatos", "cuentos", "nouvelles"]): return True
    return any(w in about for w in ["collection", "anthology", "short stories", "essays", "novellas", "stories,", " stories "]) and "a novel" not in about

# ---------- the model ----------

class Model:
    def __init__(self, name):
        from mlx_lm import load
        self.name = name
        self.model, self.tok = load(name)
        self.tokens = 0; self.seconds = 0.0
    def ask(self, instructions, prompt, max_tokens=500):
        from mlx_lm import generate
        from mlx_lm.sample_utils import make_sampler
        msgs = [{"role": "system", "content": instructions}, {"role": "user", "content": prompt}]
        try:
            text = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
        except TypeError:
            text = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)
        t = time.time()
        out = generate(self.model, self.tok, prompt=text, max_tokens=max_tokens, sampler=make_sampler(temp=0.3), verbose=False)
        self.seconds += time.time() - t
        self.tokens += len(self.tok.encode(out))
        out = re.sub(r"<think>.*?</think>", "", out, flags=re.S)
        return out.strip()

# ---------- the assistant (as in BookAssistant.swift, on-device path) ----------

def chunks(text, size):
    out, cur = [], ""
    for para in text.split("\n"):
        if len(cur) + len(para) > size and cur: out.append(cur); cur = ""
        if len(para) > size:
            while len(para) > size: out.append(para[:size]); para = para[size:]
            cur = para
        else:
            cur += ("\n" if cur else "") + para
    if cur: out.append(cur)
    return out

def combine(m, notes, book, instructions):
    cur = notes
    while len(cur) > 1:
        nxt, group, size = [], [], 0
        def flush():
            nonlocal group, size
            if not group: return
            if len(group) == 1: nxt.append(group[0])
            else:
                nxt.append(m.ask(instructions, "Notes on consecutive passages from %s, in order:\n\n%s\n\nCombine these into one summary of 100 to 150 words, keeping the order of events and the names." % (book, "\n\n".join(group))))
            group, size = [], 0
        for n in cur:
            if size + len(n) > 5500: flush()
            group.append(n); size += len(n)
        flush()
        if len(nxt) >= len(cur): return " ".join(nxt)
        cur = nxt
    return cur[0] if cur else ""

def notes_so_far(m, pt):
    instructions = "You keep concise notes on a book for its reader. Plain prose, no headings, no preamble. Only what the passage says; never invent anything."
    pieces = chunks(pt["soFar"], CHUNK)
    notes = []
    for i, p in enumerate(pieces):
        notes.append(m.ask(instructions, "Passage %d of %s:\n\n%s\n\nIn 2 to 4 sentences, note what happens here and who is involved, by name. Only what this passage says." % (i + 1, pt["work"], p)))
    return combine(m, notes, pt["work"], instructions)

RECAP_SYS = "You help someone pick a book back up after a break. Use ONLY the notes and text given, which stop exactly where the reader stopped; ignore anything you may know about this book from elsewhere. Never reveal, hint at or guess what happens next. Write in warm, plain British English. Use Markdown: short paragraphs, bold names the first time they appear, and bullet lists where asked. No preamble."
LOOKUP_SYS = "You explain things to a reader partway through a book. Use ONLY the passages given, which all come from before the reader's current point (ignore anything you may know about this book from elsewhere); never reveal, hint at or guess anything later. If the book doesn't explain the term, you may give a brief general definition, clearly labelled \"Generally:\", with nothing about this book's plot. Plain British English, Markdown, no preamble."
QUESTION_SYS = "You answer questions about a book for someone partway through it. Use ONLY the notes and passages given, which all come from before the reader's current point; ignore anything you may know about this book from elsewhere. Never reveal or guess what happens later; if the answer isn't in what they've read, say plainly that the book hasn't said yet. Plain British English, Markdown, no preamble, under 200 words."

def recap(m, pt, so_far=None):
    # The app keeps its notes on the story so far for the next ask, so the recap and the
    # question share one set of notes here too.
    if so_far is None: so_far = notes_so_far(m, pt)
    piece = "this story" if pt["collection"] else "this chapter"
    background = "What has happened so far in %s, in order:\n%s" % (piece, so_far[-2500:])
    story = m.ask(RECAP_SYS, "Reading: %s\n\n%s\n\nIn one paragraph of 80 to 130 words, retell what has happened so far, in order. Plain prose only: no heading, no list." % (pt["work"], background))
    left = m.ask(RECAP_SYS, "Reading: %s\n\nThe last lines the reader read:\n%s\n\nIn two sentences of your own words, say what is happening at this point. Don't quote the text. No heading." % (pt["work"], pt["soFar"][-1500:]))
    people = m.ask(RECAP_SYS, "Reading: %s\n\n%s\n\nThe last lines the reader read:\n%s\n\nList the 3 to 6 most important people so far, one per line, as \"- Name: who they are, in a few words\". Only people named above. No heading." % (pt["work"], background, pt["soFar"][-800:]))
    return "**The story so far**\n\n%s\n\n**Where you left off**\n\n%s\n\n**People to remember**\n\n%s" % (story, left, people)

def passages(pt, term, context):
    out = []
    text = pt["soFar"]
    ranges = []
    for mm in re.finditer(re.escape(term), text, re.I):
        s, e = max(0, mm.start() - context), min(len(text), mm.end() + context)
        if ranges and s <= ranges[-1][1]: ranges[-1] = (ranges[-1][0], e)
        else: ranges.append((s, e))
    return [text[s:e].replace("\n", " ") for s, e in ranges]

def pick(all_, max_chars):
    if sum(map(len, all_)) <= max_chars: return all_
    keep, budget = set(), max_chars
    def take(i):
        nonlocal budget
        if i not in keep and len(all_[i]) <= budget: keep.add(i); budget -= len(all_[i])
    for i in range(min(3, len(all_))): take(i)
    for i in range(len(all_) - 1, max(-1, len(all_) - 11), -1): take(i)
    step = max(1, len(all_) // 20)
    for i in range(3, len(all_), step): take(i)
    return [all_[i] for i in sorted(keep)]

def lookup(m, pt, term):
    ps = "\n".join("…%s…" % p for p in pick(passages(pt, term, 350), 5200)) or "(none)"
    return m.ask(LOOKUP_SYS, "Reading: %s. Who or what is “%s”?\n\nPassages that mention it:\n%s\n\nAnswer about “%s” only (not anyone else named in the passages): one bold sentence, then 3 to 5 short bullet points of key facts from the passages." % (pt["work"], term, ps, term))

STOP = set("what when where which who whom why how does did the and that this with from have has was were about into they their there would could should been being is are".split())

def question(m, pt, q, so_far):
    words = [w for w in re.split(r"[^a-z]+", q.lower()) if len(w) > 3 and w not in STOP][:4]
    ps = []
    for w in words: ps += passages(pt, w, 250)
    picked = "\n".join("…%s…" % p for p in pick(ps, 2500))
    return m.ask(QUESTION_SYS, "Reading: %s\nEarlier: \nSo far in %s: %s\nLatest pages: %s\nRelated passages:\n%s\n\nQuestion: %s" % (pt["work"], "this story" if pt["collection"] else "this chapter", so_far[-1800:], pt["soFar"][-1200:], picked, q))

def main():
    a = argparse.ArgumentParser()
    a.add_argument("--model", required=True); a.add_argument("--plan", required=True); a.add_argument("--out", required=True)
    args = a.parse_args()
    plan = json.load(open(args.plan))
    t0 = time.time(); m = Model(args.model); load_s = time.time() - t0
    results = {"model": args.model, "loadSeconds": round(load_s, 1), "results": []}
    for item in plan["items"]:
        book = load_epub(item["file"])
        coll = is_collection(book)
        want = item.get("chapter", "").lower()
        ch = next((c for c in book["chapters"] if want and want in c["title"].lower()), None)
        if not ch: print("chapter not found:", want, file=sys.stderr); continue
        at = item.get("at", 0.5)
        so_far = ch["text"][: int(len(ch["text"]) * at)]
        line = "“%s” by %s" % (book["title"], book["author"])
        work = "“%s”, one of the separate pieces in %s. Treat it on its own: ignore every other piece in the book" % (ch["title"], line) if coll else line
        pt = {"soFar": so_far, "work": work, "collection": coll}
        asks = ([("recap", "")] if item.get("recap", True) else []) + [("lookup", t) for t in item.get("lookup", [])] + [("question", q) for q in item.get("questions", [])]
        notes_cache = None
        for mode, term in asks:
            t = time.time(); tok0, s0 = m.tokens, m.seconds
            if mode == "recap":
                if notes_cache is None: notes_cache = notes_so_far(m, pt)
                ans = recap(m, pt, notes_cache)
            elif mode == "lookup": ans = lookup(m, pt, term)
            else:
                if notes_cache is None: notes_cache = notes_so_far(m, pt)
                ans = question(m, pt, term, notes_cache)
            gen_s = m.seconds - s0
            results["results"].append({"chapter": ch["title"], "at": at, "mode": mode, "term": term, "seconds": round(time.time() - t, 1),
                                       "tokensPerSecond": round((m.tokens - tok0) / gen_s, 1) if gen_s else None,
                                       "answer": ans, "readerStoppedAt": so_far[-600:]})
            json.dump(results, open(args.out, "w"), indent=2, ensure_ascii=False)
            print(mode, term, round(time.time() - t, 1), "s", file=sys.stderr)
    json.dump(results, open(args.out, "w"), indent=2, ensure_ascii=False)

if __name__ == "__main__":
    main()
