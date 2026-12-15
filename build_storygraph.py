#!/usr/bin/env python3
"""
build_storygraph.py — PC Graphify-Style Book Indexer for StoryGraph KOReader Plugin.
Parses .epub and .pdf books into compact, spoiler-indexed Lua tables (<book>.storygraph.lua).
Supports --mode offline (zero API keys) and --mode llm (OpenAI-compatible or Google Gemini).
"""

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
import zipfile
from collections import Counter, defaultdict
from html.parser import HTMLParser
from xml.etree import ElementTree as ET

CHARS_PER_VPAGE = 1500
LLM_CHUNK_WORDS = 3000

STOPWORDS = {
    "The", "A", "An", "And", "Or", "But", "If", "In", "On", "At", "To", "For",
    "Of", "With", "By", "From", "As", "Is", "Was", "Were", "Are", "Be", "Been",
    "He", "She", "It", "They", "We", "You", "I", "His", "Her", "Their", "My",
    "This", "That", "These", "Those", "What", "When", "Where", "Who", "Why", "How",
    "Chapter", "Part", "Book", "Section", "Page", "Monday", "Tuesday", "Wednesday",
    "Thursday", "Friday", "Saturday", "Sunday", "January", "February", "March",
    "April", "May", "June", "July", "August", "September", "October", "November",
    "December", "Yes", "No", "Not", "All", "Some", "One", "Two", "Three", "Now",
    "Then", "There", "Here", "After", "Before", "While", "Until", "Because",
    "However", "Although", "Though", "Mr", "Mrs", "Ms", "Dr", "Sir", "Lord", "Lady",
}


class _PlainTextHTMLParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self._chunks = []
        self._skip = False

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style", "head"):
            self._skip = True
        elif tag in ("p", "div", "br", "h1", "h2", "h3", "h4", "li", "blockquote"):
            self._chunks.append("\n")

    def handle_endtag(self, tag):
        if tag in ("script", "style", "head"):
            self._skip = False
        elif tag in ("p", "div", "h1", "h2", "h3", "h4", "li", "blockquote"):
            self._chunks.append("\n")

    def handle_data(self, data):
        if not self._skip:
            self._chunks.append(data)

    def get_text(self):
        raw = "".join(self._chunks)
        return re.sub(r"[ \t]+", " ", re.sub(r"\n{3,}", "\n\n", raw)).strip()


def html_to_text(html_bytes):
    html_str = html_bytes.decode("utf-8", errors="replace") if isinstance(html_bytes, bytes) else html_bytes
    try:
        from bs4 import BeautifulSoup  # type: ignore
        soup = BeautifulSoup(html_str, "html.parser")
        for tag in soup(["script", "style", "head"]):
            tag.decompose()
        txt = soup.get_text(separator="\n")
        return re.sub(r"[ \t]+", " ", re.sub(r"\n{3,}", "\n\n", txt)).strip()
    except ImportError:
        p = _PlainTextHTMLParser()
        p.feed(html_str)
        return p.get_text()


def parse_epub(path):
    """Extract spine-ordered text from an EPUB using ebooklib (with zipfile fallback)."""
    texts = []
    title = os.path.splitext(os.path.basename(path))[0]
    try:
        import ebooklib  # type: ignore
        from ebooklib import epub  # type: ignore
        book = epub.read_epub(path, {"ignore_ncx": True})
        t_meta = book.get_metadata("DC", "title")
        if t_meta and t_meta[0] and t_meta[0][0]:
            title = str(t_meta[0][0])
        for item_id, _linear in book.spine:
            item = book.get_item_with_id(item_id)
            if item and item.get_type() == ebooklib.ITEM_DOCUMENT:
                t = html_to_text(item.get_content())
                if t:
                    texts.append(t)
    except ImportError:
        with zipfile.ZipFile(path, "r") as zf:
            container = ET.fromstring(zf.read("META-INF/container.xml"))
            opf_rel = container.find(".//{*}rootfile").attrib["full-path"]
            opf_dir = os.path.dirname(opf_rel)
            opf = ET.fromstring(zf.read(opf_rel))
            t_el = opf.find(".//{*}title")
            if t_el is not None and t_el.text:
                title = t_el.text.strip()
            manifest = {}
            for it in opf.findall(".//{*}manifest/{*}item"):
                manifest[it.attrib["id"]] = it.attrib["href"]
            for ref in opf.findall(".//{*}spine/{*}itemref"):
                href = manifest.get(ref.attrib["idref"])
                if not href:
                    continue
                full = os.path.normpath(os.path.join(opf_dir, href)).replace("\\", "/")
                if full in zf.namelist():
                    t = html_to_text(zf.read(full))
                    if t:
                        texts.append(t)
    return title, "\n\n".join(texts)


def parse_pdf(path):
    """Extract page-ordered text from a PDF using PyMuPDF (fitz)."""
    try:
        import fitz  # type: ignore
    except ImportError:
        sys.exit("ERROR: PyMuPDF (fitz) is required for PDF files. Run: pip install pymupdf")
    doc = fitz.open(path)
    title = (doc.metadata or {}).get("title") or os.path.splitext(os.path.basename(path))[0]
    pages = []
    for page in doc:
        t = page.get_text("text") or ""
        if t.strip():
            pages.append(t.strip())
    doc.close()
    return title, "\n\n".join(pages)


def slice_virtual_pages(full_text):
    """Slice text into ~1,500-char virtual page blocks with approx_page and pct (0.0000..1.0000)."""
    blocks = []
    n = len(full_text)
    if n == 0:
        return blocks
    pos = 0
    while pos < n:
        end = min(n, pos + CHARS_PER_VPAGE)
        if end < n:
            sp = full_text.rfind(" ", pos + int(CHARS_PER_VPAGE * 0.7), end)
            if sp > pos:
                end = sp
        chunk = full_text[pos:end].strip()
        if chunk:
            blocks.append({"text": chunk, "start": pos, "end": end})
        pos = end + 1 if end < n and full_text[end] == " " else end

    total = max(1, len(blocks))
    for i, b in enumerate(blocks, 1):
        b["approx_page"] = i
        b["pct"] = round(i / total, 4)
    return blocks


def extract_offline(blocks):
    """Heuristic proper-noun entity + alias merge + co-occurrence/action edge extractor."""
    proper_rx = re.compile(r"\b([A-Z][a-z]{2,}(?:\s+[A-Z][a-z]{2,}){0,2})\b")
    sent_rx = re.compile(r"[^.!?\n]+[.!?]?")

    freq = Counter()
    first_seen = {}
    block_entities = defaultdict(set)

    for b in blocks:
        p, pct = b["approx_page"], b["pct"]
        for m in proper_rx.finditer(b["text"]):
            cand = m.group(1).strip()
            parts = cand.split()
            if all(w in STOPWORDS for w in parts):
                continue
            if parts[0] in STOPWORDS and len(parts) > 1:
                cand = " ".join(parts[1:])
            if cand in STOPWORDS or len(cand) < 3:
                continue
            freq[cand] += 1
            if cand not in first_seen:
                first_seen[cand] = (p, pct)
            block_entities[p].add(cand)

    # Keep recurring entities (>= 2 mentions, capped at top 120 for Kindle speed)
    kept = [name for name, c in freq.most_common(150) if c >= 2][:120]
    kept_set = set(kept)

    # Merge single-word first/last names into multi-word canonical names when unambiguous
    alias_to_canon = {}
    multi = [n for n in kept if " " in n]
    for single in [n for n in kept if " " not in n]:
        owners = [m for m in multi if single in m.split()]
        if len(owners) == 1:
            alias_to_canon[single] = owners[0]

    nodes = {}
    for name in kept:
        canon = alias_to_canon.get(name, name)
        p, pct = first_seen[name]
        if canon not in nodes:
            nodes[canon] = {
                "id": canon,
                "name": canon,
                "aliases": [],
                "first_seen_page": p,
                "first_seen_pct": pct,
            }
        else:
            if pct < nodes[canon]["first_seen_pct"]:
                nodes[canon]["first_seen_page"] = p
                nodes[canon]["first_seen_pct"] = pct
        if name != canon and name not in nodes[canon]["aliases"]:
            nodes[canon]["aliases"].append(name)

    # Extract chronological sentence-level interaction edges
    edges = []
    seen_edge = set()
    canon_names = sorted(nodes.keys(), key=len, reverse=True)
    alias_lookup = {a: c for a, c in alias_to_canon.items()}
    for c in canon_names:
        alias_lookup[c] = c

    for b in blocks:
        p, pct = b["approx_page"], b["pct"]
        present = {alias_lookup[e] for e in block_entities[p] if e in alias_lookup}
        if len(present) < 2:
            continue
        for s_m in sent_rx.finditer(b["text"]):
            sent = re.sub(r"\s+", " ", s_m.group(0)).strip()
            if len(sent) < 20 or len(sent) > 220:
                continue
            hits = []
            for ent in present:
                if ent in sent or any(al in sent for al in nodes[ent]["aliases"]):
                    hits.append(ent)
            if len(hits) >= 2:
                src, dst = hits[0], hits[1]
                sig = (src, dst, p, sent[:40])
                if sig not in seen_edge:
                    seen_edge.add(sig)
                    edges.append({
                        "source": src,
                        "target": dst,
                        "event": sent,
                        "page": p,
                        "pct": pct,
                    })
                if len(edges) >= 1200:
                    break
        if len(edges) >= 1200:
            break

    return list(nodes.values()), edges


def call_llm_chunk(chunk_text, start_page, end_page, start_pct, end_pct, api_base, api_key, model):
    """Query an OpenAI-compatible or Google Gemini endpoint for strict JSON entities & edges."""
    prompt = (
        f"Analyze ONLY this book excerpt (pages {start_page}-{end_page}, progress {start_pct}-{end_pct}). "
        "Do NOT use outside plot knowledge. Return ONLY valid JSON with keys "
        '"entities" (array of {name, aliases}) and "edges" (array of {source, target, event, page, pct}). '
        "Keep event summaries under 140 characters.\n\nEXCERPT:\n" + chunk_text
    )

    is_gemini = "generativelanguage.googleapis.com" in api_base
    if is_gemini:
        url = f"{api_base.rstrip('/')}/models/{model}:generateContent?key={api_key}"
        body = {
            "contents": [{"parts": [{"text": prompt}]}],
            "generationConfig": {"responseMimeType": "application/json", "temperature": 0.1},
        }
        headers = {"Content-Type": "application/json"}
    else:
        url = f"{api_base.rstrip('/')}/chat/completions"
        body = {
            "model": model,
            "temperature": 0.1,
            "response_format": {"type": "json_object"},
            "messages": [{"role": "user", "content": prompt}],
        }
        headers = {"Content-Type": "application/json", "Authorization": f"Bearer {api_key}"}

    req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"), headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.loads(resp.read().decode("utf-8"))

    if is_gemini:
        raw_txt = data["candidates"][0]["content"]["parts"][0]["text"]
    else:
        raw_txt = data["choices"][0]["message"]["content"]
    raw_txt = re.sub(r"^```json\s*|\s*```$", "", raw_txt.strip())
    return json.loads(raw_txt)


def extract_llm(blocks, api_base, api_key, model):
    """Chunk blocks into ~3,000-word segments and merge LLM-extracted entities/edges."""
    nodes = {}
    edges = []

    i = 0
    while i < len(blocks):
        chunk_blocks = []
        words = 0
        while i < len(blocks) and words < LLM_CHUNK_WORDS:
            chunk_blocks.append(blocks[i])
            words += len(blocks[i]["text"].split())
            i += 1
        sp, ep = chunk_blocks[0]["approx_page"], chunk_blocks[-1]["approx_page"]
        spct, epct = chunk_blocks[0]["pct"], chunk_blocks[-1]["pct"]
        combined = "\n".join(b["text"] for b in chunk_blocks)
        try:
            res = call_llm_chunk(combined, sp, ep, spct, epct, api_base, api_key, model)
        except (urllib.error.URLError, KeyError, json.JSONDecodeError) as exc:
            print(f"[warn] LLM chunk p.{sp}-{ep} failed: {exc}", file=sys.stderr)
            continue

        for ent in res.get("entities", []):
            name = str(ent.get("name", "")).strip()
            if not name:
                continue
            if name not in nodes:
                nodes[name] = {
                    "id": name,
                    "name": name,
                    "aliases": list(ent.get("aliases") or []),
                    "first_seen_page": sp,
                    "first_seen_pct": spct,
                }
        for ed in res.get("edges", []):
            src = str(ed.get("source", "")).strip()
            dst = str(ed.get("target", "")).strip()
            evt = str(ed.get("event", "")).strip()
            if not (src and dst and evt):
                continue
            pg = int(ed.get("page") or sp)
            pct = float(ed.get("pct") or spct)
            edges.append({"source": src, "target": dst, "event": evt, "page": pg, "pct": round(pct, 4)})
            for n in (src, dst):
                if n not in nodes:
                    nodes[n] = {"id": n, "name": n, "aliases": [], "first_seen_page": pg, "first_seen_pct": round(pct, 4)}

    return list(nodes.values()), edges


def lua_str(s):
    s = str(s).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "")
    return f'"{s}"'


def write_lua_graph(out_path, meta, nodes, edges):
    """Serialize deduplicated graph as a clean Lua table loadable via dofile()."""
    lines = ["return {", "  meta = {"]
    lines.append(f"    title = {lua_str(meta['title'])},")
    lines.append(f"    mode = {lua_str(meta['mode'])},")
    lines.append(f"    total_vpages = {meta['total_vpages']},")
    lines.append("  },")

    lines.append("  nodes = {")
    for n in sorted(nodes, key=lambda x: x["first_seen_pct"]):
        al = ", ".join(lua_str(a) for a in n.get("aliases", []))
        lines.append(
            f"    {{ id = {lua_str(n['id'])}, name = {lua_str(n['name'])}, "
            f"aliases = {{ {al} }}, first_seen_page = {n['first_seen_page']}, "
            f"first_seen_pct = {n['first_seen_pct']:.4f} }},"
        )
    lines.append("  },")

    lines.append("  edges = {")
    for e in sorted(edges, key=lambda x: x["pct"]):
        lines.append(
            f"    {{ source = {lua_str(e['source'])}, target = {lua_str(e['target'])}, "
            f"event = {lua_str(e['event'])}, page = {e['page']}, pct = {e['pct']:.4f} }},"
        )
    lines.append("  },")
    lines.append("}")

    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def main():
    ap = argparse.ArgumentParser(description="Build KOReader .storygraph.lua sidecar from EPUB or PDF.")
    ap.add_argument("book", help="Path to .epub or .pdf file")
    ap.add_argument("--mode", choices=["offline", "llm"], default="offline")
    ap.add_argument("--api-base", default="https://generativelanguage.googleapis.com/v1beta")
    ap.add_argument("--api-key", default=os.environ.get("STORYGRAPH_API_KEY", ""))
    ap.add_argument("--model", default="gemini-2.5-flash")
    ap.add_argument("--out", help="Optional custom output .storygraph.lua path")
    args = ap.parse_args()

    ext = os.path.splitext(args.book)[1].lower()
    if ext == ".epub":
        title, text = parse_epub(args.book)
    elif ext == ".pdf":
        title, text = parse_pdf(args.book)
    else:
        sys.exit(f"Unsupported book format: {ext}")

    blocks = slice_virtual_pages(text)
    if args.mode == "llm":
        if not args.api_key:
            sys.exit("ERROR: --api-key (or STORYGRAPH_API_KEY) is required for --mode llm")
        nodes, edges = extract_llm(blocks, args.api_base, args.api_key, args.model)
    else:
        nodes, edges = extract_offline(blocks)

    book_dir = os.path.dirname(os.path.abspath(args.book))
    base = os.path.splitext(os.path.basename(args.book))[0]
    out_path = args.out or os.path.join(book_dir, f"{base}.storygraph.lua")
    write_lua_graph(out_path, {"title": title, "mode": args.mode, "total_vpages": len(blocks)}, nodes, edges)
    print(f"Wrote {out_path} ({len(nodes)} nodes, {len(edges)} edges, {len(blocks)} vpages)")


if __name__ == "__main__":
    main()
