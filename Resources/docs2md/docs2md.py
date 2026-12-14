#!/usr/bin/env python3
"""
docs2md — merge every PDF and PowerPoint in a folder into ONE navigable Markdown file.

Nothing left out
  * Every page and slide is emitted. A completeness check compares the output of
    each page/slide with its raw text layer and appends anything the structured
    pass missed.
  * PDF: multi-column reading order, headings, paragraphs, lists, tables, links
    (web and internal), bookmarks, comments, highlights, form fields, file
    attachments (embedded PDFs/PPTX are converted too), running headers/footers
    (shown once instead of on every page), scanned or outlined-text pages and
    garbled-font pages (OCR with --ocr), password-protected files (--password),
    damaged files (auto-repaired).
  * PPTX: titles, bullet levels, tables, charts, groups, SmartArt, notes, alt
    text, hidden slides, text in pictures (--ocr).
  * --images extracts pictures into an assets folder and links them in place.

Fast
  * Files run in parallel; big PDFs are split into page chunks across cores.
  * Results are cached by (path, size, mtime, options); re-runs only redo changes.

Usage
  python docs2md.py <folder> [-o out.md] [--images] [--ocr] [--password PW] ...
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import time
import unicodedata
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path
from urllib.parse import quote

__version__ = "1.0.0"
SUPPORTED = {".pdf", ".pptx", ".pptm", ".ppsx"}
CACHE_VERSION = "8"
FILE_TOKEN = "@@F@@"        # replaced by the file's anchor at assembly time
ASSET_TOKEN = "@@ASSETS@@"  # replaced by the assets folder path at assembly time
EMPTY_STATS = {"units": 0, "chars": 0, "tables": 0, "images": 0, "ocr_pages": 0, "recovered_lines": 0}


# --------------------------------------------------------------------------- #
# helpers
# --------------------------------------------------------------------------- #
_NORM_RE = re.compile(r"[\s\-\u00ad\u2010\u2011\u2013\u2014\u2022\u25aa\u25cf\u25e6\u00b7\u2023\u2043*#_\[\]\\`]")
_INVISIBLE_RE = re.compile(r"[\u00ad\u200b\u200c\u200d\u2060\ufeff\x00-\x08\x0b\x0c\x0e-\x1f]")


def norm(s: str) -> str:
    """Formatting-insensitive form used by the completeness check."""
    return _NORM_RE.sub("", unicodedata.normalize("NFKC", s or "")).lower()


def clean(s: str) -> str:
    return _INVISIBLE_RE.sub("", unicodedata.normalize("NFC", s or ""))


def md_escape_cell(s) -> str:
    s = "" if s is None else clean(str(s))
    return s.replace("|", "\\|").replace("\r", " ").replace("\n", "<br>").strip()


def rows_to_md_table(rows: list[list]) -> str:
    rows = [r for r in rows if r is not None]
    if not rows:
        return ""
    width = max(len(r) for r in rows)
    rows = [[md_escape_cell(c) for c in r] + [""] * (width - len(r)) for r in rows]
    keep = [j for j in range(width) if any(r[j] for r in rows)] or [0]  # drop phantom empty columns
    rows = [[r[j] for j in keep] for r in rows]
    out = ["| " + " | ".join(rows[0]) + " |", "|" + "---|" * len(keep)]
    out += ["| " + " | ".join(r) + " |" for r in rows[1:]]
    return "\n".join(out)


def missing_lines(raw_text: str, written: str, ignore=None) -> list[str]:
    """Lines from the raw text layer whose content never made it into the output."""
    have = norm(written)
    miss, seen = [], set()
    for line in raw_text.splitlines():
        key = norm(line)
        if not key or key in seen or key in have or (ignore and ignore(line)):
            continue
        seen.add(key)
        miss.append(clean(line.strip()))
    return miss


def hf_matcher(hf: list[dict]):
    """Returns f(line, page_no) -> True if the line is a running header/footer on that page."""
    exact = {h["exact"]: h["sample"] for h in hf if h["exact"]}
    pats = {h["pattern"]: (h["offset"], h["sample"]) for h in hf if h["pattern"]}
    if not hf:
        return None

    def match(line: str, pno: int) -> str | None:
        """The header/footer sample this line matches on page pno, else None."""
        t = re.sub(r"\s+", " ", line.strip().lower())
        if not t:
            return None
        if t in exact:
            return exact[t]
        hit = pats.get(hf_key(line))
        if hit is None:
            return None
        m = re.search(r"\d+", line)
        return hit[1] if m and int(m.group()) - pno == hit[0] else None
    return match


def hf_key(line: str) -> str:
    """Key for running-header/footer matching: case, spacing and numbers ignored."""
    return re.sub(r"\d+", "#", re.sub(r"\s+", " ", line.strip().lower()))


def anchor(name: str) -> str:
    a = re.sub(r"[^\w\- ]", "", name.lower().replace("/", " ").replace(".", " ")).strip()
    return re.sub(r"[\s_]+", "-", a) or "file"


def garbled_ratio(text: str) -> float:
    chars = [c for c in text if not c.isspace()]
    if len(chars) < 20:
        return 0.0
    bad = sum(1 for c in chars if c == "\ufffd" or 0xE000 <= ord(c) <= 0xF8FF or ord(c) < 32)
    return bad / len(chars)


def save_asset(assets_dir: str, data: bytes, ext: str) -> str:
    """Store bytes content-addressed (dedupes repeated logos etc.); returns file name."""
    ext = (ext or "bin").lower().replace("jpeg", "jpg")
    name = hashlib.sha1(data).hexdigest()[:16] + "." + ext
    dest = Path(assets_dir) / name
    if not dest.exists():
        Path(assets_dir).mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(f".{os.getpid()}.tmp")
        tmp.write_bytes(data)
        os.replace(tmp, dest)
    return name


def new_result(md: str = "", warnings=None) -> dict:
    return {"md": md, "warnings": warnings or [], "stats": dict(EMPTY_STATS),
            "bookmarks": [], "headings": [], "meta": {}, "hf": []}


# --------------------------------------------------------------------------- #
# PDF: text structure
# --------------------------------------------------------------------------- #
BULLET_RE = re.compile(r"^\s*([\u2022\u25aa\u25cf\u25e6\u2023\u2043\u00b7\u25a0\u25a1\u2713\u2714*\-\u2013]|\(?\d{1,3}[.)]|\(?[a-zA-Z][.)])\s+")
BULLET_CHARS = "\u2022\u25aa\u25cf\u25e6\u2023\u2043\u00b7\u25a0\u25a1\u2713\u2714*-\u2013"


def _body_size(pages_dicts) -> float:
    """Most common font size by character count = body text size."""
    counts: dict[float, int] = {}
    for d in pages_dicts:
        for b in d["blocks"]:
            for l in b.get("lines", ()):
                for sp in l["spans"]:
                    k = round(sp["size"], 1)
                    counts[k] = counts.get(k, 0) + len(sp["text"].strip())
    return max(counts, key=counts.get) if counts else 11.0


def _reflow(lines: list[str]) -> str:
    """Join hard-wrapped lines into paragraphs, de-hyphenate, keep list items on their own lines."""
    out: list[str] = []
    for ln in (clean(l).strip() for l in lines):
        if not ln:
            continue
        m = BULLET_RE.match(ln)
        if m:
            marker = m.group(1)
            out.append(("- " + ln[m.end():]) if marker in BULLET_CHARS else ln)
        elif not out:
            out.append(ln)
        elif re.search(r"[a-z]-$", out[-1]) and ln[:1].islower():
            out[-1] = out[-1][:-1] + ln
        else:
            out[-1] += " " + ln
    if out and out[0][:1] in "#>" and not out[0].startswith("- "):
        out[0] = "\\" + out[0]  # literal '#' or '>' must not become Markdown syntax
    return "\n".join(out)


def _block_md(block: dict, body: float) -> tuple[str, int]:
    """Markdown for one text block, plus its heading level (0 = not a heading)."""
    lines, sizes, bold_chars, chars = [], [], 0, 0
    for l in block.get("lines", ()):
        txt = "".join(sp["text"] for sp in l["spans"])
        if txt.strip():
            lines.append(txt)
        for sp in l["spans"]:
            n = len(sp["text"].strip())
            chars += n
            sizes.append((sp["size"], n))
            if sp["flags"] & 16:  # bold
                bold_chars += n
    if not lines:
        return "", 0
    text = _reflow(lines)
    size = max(sizes, key=lambda t: t[1])[0] if sizes else body
    short = len(text) <= 150 and len(lines) <= 3 and "\n" not in text and not text.startswith("- ")
    if short and size >= body * 1.6:
        return "#### " + text.lstrip("\\"), 1
    if short and size >= body * 1.2:
        return "##### " + text.lstrip("\\"), 2
    if short and chars and bold_chars / chars > 0.9 and len(text) <= 100:
        return f"**{text}**", 0
    return text, 0


def _reading_order(items: list[tuple], page_width: float) -> list[tuple]:
    """Order (rect, md, ...) items: full-width items split the page into bands;
    inside a band, side-by-side columns are read top-to-bottom, left to right."""
    items = sorted(items, key=lambda it: (it[0].y0, it[0].x0))
    out, band = [], []

    def flush():
        if not band:
            return
        groups: list[list] = []  # merge overlapping x-ranges into columns
        for it in sorted(band, key=lambda it: it[0].x0):
            if groups and it[0].x0 < max(g[0].x1 for g in groups[-1]) - 2:
                groups[-1].append(it)
            else:
                groups.append([it])
        is_columns = len(groups) >= 2 and all(
            sum(g_[0].width for g_ in g) / len(g) >= 0.18 * page_width for g in groups)
        if is_columns:
            for g in groups:
                out.extend(sorted(g, key=lambda it: (it[0].y0, it[0].x0)))
        else:
            out.extend(sorted(band, key=lambda it: (round(it[0].y0 / 3), it[0].x0)))
        band.clear()

    for it in items:
        if it[0].width >= 0.55 * page_width:
            flush()
            out.append(it)
        else:
            band.append(it)
    flush()
    return out


def _apply_links(page, page_md: str) -> str:
    """Web links → [text](url); internal links → [text](#page-anchor). Unplaceable links are listed."""
    import pymupdf
    unplaced = []
    for ln in page.get_links():
        if ln.get("kind") == pymupdf.LINK_URI and ln.get("uri"):
            target = ln["uri"]
        elif ln.get("kind") == pymupdf.LINK_GOTO and ln.get("page", -1) >= 0:
            target = f"#{FILE_TOKEN}-p{ln['page'] + 1}"
        else:
            continue
        txt = clean(page.get_textbox(ln["from"])).strip().replace("\n", " ")
        if txt and len(txt) > 1 and txt in page_md and f"[{txt}](" not in page_md:
            page_md = page_md.replace(txt, f"[{txt}]({target})", 1)
        elif not target.startswith("#") and target not in page_md:
            unplaced.append(f"- {txt + ': ' if txt else ''}<{target}>")
    if unplaced:
        page_md += "\n\n**Links:**\n" + "\n".join(dict.fromkeys(unplaced))
    return page_md


def _annotations_md(page) -> list[str]:
    out = []
    for a in page.annots() or []:
        kind = a.type[1]
        info = a.info or {}
        content = clean(info.get("content") or "").strip()
        who = f" ({info['title']})" if info.get("title") else ""
        if kind in ("Highlight", "Underline", "StrikeOut", "Squiggly"):
            marked = clean(page.get_textbox(a.rect)).strip().replace("\n", " ")
            if marked:
                out.append(f"- _{kind}{who}:_ \u201c{marked}\u201d" + (f" — {content}" if content else ""))
                continue
        if kind == "FileAttachment":
            try:
                fi = a.file_info
                out.append(f"- _Attached file{who}:_ {fi.get('filename')} ({fi.get('size', '?')} bytes)"
                           + (f" — {content}" if content else ""))
                continue
            except Exception:
                pass
        if content:
            out.append(f"- _{kind} comment{who}:_ {content}")
    for w in page.widgets() or []:
        if w.field_name:
            val = w.field_value
            out.append(f"- _Form field_ **{clean(w.field_name)}**: {'' if val in (None, 'Off') else clean(str(val))}")
    return out


def _has_vector_ink(page) -> bool:
    """No text and no images, but drawings cover a visible share of the page
    (typically text converted to outlines). A lone rule or frame does not count."""
    if not page.get_cdrawings():
        return False
    import pymupdf
    pix = page.get_pixmap(dpi=40, colorspace=pymupdf.csGRAY)
    samples = pix.samples
    dark = sum(1 for b in samples if b < 200)
    return dark / max(1, len(samples)) >= 0.002


def _ocr_page_text(page, lang: str, full: bool = True) -> str:
    tp = page.get_textpage_ocr(full=full, dpi=300, language=lang)
    return clean(page.get_text("text", textpage=tp))


def open_pdf(path_or_bytes, passwords: list[str]):
    import pymupdf
    doc = pymupdf.open(stream=path_or_bytes, filetype="pdf") if isinstance(path_or_bytes, bytes) \
        else pymupdf.open(path_or_bytes)
    if doc.needs_pass:
        for pw in [""] + list(passwords or []):
            if doc.authenticate(pw):
                break
        else:
            doc.close()
            return None
    return doc


# --------------------------------------------------------------------------- #
# PDF: whole-document pre-pass (page count, running headers/footers)
# --------------------------------------------------------------------------- #
def analyze_pdf(path: str, passwords: list[str]) -> dict:
    import pymupdf
    pymupdf.TOOLS.mupdf_display_errors(False)
    try:
        doc = open_pdf(path, passwords)
    except Exception:
        return {"pages": 0, "hf": []}
    if doc is None:
        return {"pages": 0, "hf": []}
    n = doc.page_count
    occ: dict[str, list] = {}   # hf_key -> [(page_no, line)]
    if n >= 4:
        for page in doc:
            r = page.rect
            for band in (pymupdf.Rect(r.x0, r.y0, r.x1, r.y0 + r.height * 0.1),
                         pymupdf.Rect(r.x0, r.y1 - r.height * 0.1, r.x1, r.y1)):
                for line in page.get_text("text", clip=band).splitlines():
                    if line.strip():
                        occ.setdefault(hf_key(line), []).append((page.number + 1, line.strip()))
    need = max(3, int(0.4 * n))
    hf = []
    for key, hits in occ.items():
        pages = {p for p, _ in hits}
        if len(pages) < need:
            continue
        texts = {re.sub(r"\s+", " ", t.lower()) for _, t in hits}
        if len(texts) == 1:  # identical on every page
            hf.append({"exact": texts.pop(), "pattern": None, "offset": 0, "sample": hits[0][1], "count": len(pages)})
            continue
        # text differs only in a number: remove only if that number is the page number (+ fixed offset)
        offsets = [int(m.group()) - p for p, t in hits if (m := re.search(r"\d+", t))]
        if offsets:
            best = max(set(offsets), key=offsets.count)
            if offsets.count(best) >= 0.8 * len(hits) and "#" in key:
                hf.append({"exact": None, "pattern": key, "offset": best,
                           "sample": hits[0][1], "count": len(pages)})
    doc.close()
    return {"pages": n, "hf": hf}


# --------------------------------------------------------------------------- #
# PDF: conversion of a page range
# --------------------------------------------------------------------------- #
def convert_pdf(path, opts: dict, start: int = 0, end: int | None = None,
                hf: list | None = None, nested: bool = False) -> dict:
    import pymupdf
    pymupdf.TOOLS.mupdf_display_errors(False)
    pymupdf.TOOLS.reset_mupdf_warnings()

    res = new_result()
    warnings, stats, parts = res["warnings"], res["stats"], []
    doc = open_pdf(path, opts.get("passwords"))
    if doc is None:
        res["md"] = "_Password-protected PDF — could not open. Re-run with --password._\n"
        warnings.append("password-protected, skipped (use --password)")
        return res

    end = doc.page_count if end is None else min(end, doc.page_count)
    head = start == 0
    hf = hf or []
    is_hf = hf_matcher(hf)
    lang = opts.get("ocr_lang", "eng")
    assets = opts.get("assets_dir") if opts.get("images") else None

    if head:
        md = doc.metadata or {}
        res["meta"] = {k: clean(v) for k, v in md.items()
                       if v and k in ("title", "author", "subject", "keywords", "creator", "creationDate")}
        res["bookmarks"] = [(lvl, clean(t), pg) for lvl, t, pg in doc.get_toc(simple=True)]
        if getattr(doc, "is_repaired", False):
            warnings.append("file was damaged; it was repaired automatically, check the text")
        res["attachments"] = "\n".join(_attachments_md(doc, opts, res))

    pages = list(doc.pages(start, end))
    flags = pymupdf.TEXT_PRESERVE_WHITESPACE | pymupdf.TEXT_MEDIABOX_CLIP
    def safe_dict(p):
        try:
            return p.get_text("dict", sort=True, flags=flags)
        except Exception:
            return {"blocks": []}  # completeness check / fallback recovers the text
    dicts = [safe_dict(p) for p in pages]
    body_size = _body_size(dicts)
    done_xrefs: set[int] = set()
    hf_removed: dict[str, int] = {}

    for page, pdict in zip(pages, dicts):
        stats["units"] += 1
        pno = page.number + 1
        try:
            pr = page.rect
            items: list[tuple] = []  # (rect, markdown, heading_level)

            # 1) tables (only on pages with ruling lines; the finder is expensive)
            table_rects = []
            if opts.get("tables", True):
                try:
                    n_lines = sum(1 for d in page.get_cdrawings() for it in d.get("items", ())
                                  if it[0] in ("l", "re", "qu"))
                    for t in (page.find_tables().tables if n_lines >= 3 else []):
                        rows = t.extract()
                        if rows and any(any(c for c in r) for r in rows):
                            rect = pymupdf.Rect(t.bbox)
                            table_rects.append(rect)
                            items.append((rect, rows_to_md_table(rows), 0))
                            stats["tables"] += 1
                except Exception as e:
                    warnings.append(f"p{pno}: table detection failed ({e})")

            # 2) text blocks outside tables, minus running headers/footers
            removed_hf: list[tuple] = []
            for b in pdict["blocks"]:
                if b.get("type", 0) != 0:
                    continue
                r = pymupdf.Rect(b["bbox"])
                if any(tr.intersects(r) and (tr & r).get_area() > 0.6 * r.get_area() for tr in table_rects):
                    continue
                if is_hf and (r.y1 <= pr.y0 + pr.height * 0.1 + 2 or r.y0 >= pr.y1 - pr.height * 0.1 - 2):
                    kept, gone = [], []
                    for l in b["lines"]:
                        hit = is_hf("".join(s["text"] for s in l["spans"]), pno)
                        (gone if hit else kept).append(hit or l)
                    if gone:
                        removed_hf.append((r, b, gone))
                        if not kept:
                            continue
                        b = dict(b, lines=kept)
                md, level = _block_md(b, body_size)
                if md:
                    items.append((r, md, level))

            if removed_hf and not any(md for _, md, _ in items):
                for r, b, _ in removed_hf:  # header was the page's only text: keep it
                    md, level = _block_md(b, body_size)
                    items.append((r, md, level))
                page_hf = None
            else:
                for _, _, gone in removed_hf:
                    for sample in set(gone):
                        hf_removed[sample] = hf_removed.get(sample, 0) + 1
                page_hf = (lambda line, _p=pno: bool(is_hf(line, _p))) if is_hf else None

            # 3) pictures (--images)
            img_infos = page.get_image_info(xrefs=True)
            if assets:
                for info in img_infos:
                    xref, rect = info.get("xref", 0), pymupdf.Rect(info["bbox"]) & pr
                    if rect.is_empty or rect.width * rect.height < 32 * 32 or info.get("width", 0) * info.get("height", 0) < 48 * 48:
                        continue
                    try:
                        if xref and xref in done_xrefs:
                            continue
                        if xref:
                            done_xrefs.add(xref)
                            img = doc.extract_image(xref)
                            data, ext = img["image"], img["ext"]
                            if ext not in ("png", "jpg", "jpeg", "gif", "webp") or img.get("smask"):
                                pix = pymupdf.Pixmap(doc, xref)
                                if pix.alpha or pix.n - pix.alpha > 3:
                                    pix = pymupdf.Pixmap(pymupdf.csRGB, pix)
                                data, ext = pix.tobytes("png"), "png"
                        else:  # inline image: render its area
                            data, ext = page.get_pixmap(clip=rect, dpi=150).tobytes("png"), "png"
                        name = save_asset(assets, data, ext)
                        items.append((rect, f"![Image, page {pno}]({ASSET_TOKEN}/{name})", 0))
                        stats["images"] += 1
                    except Exception as e:
                        warnings.append(f"p{pno}: image extract failed ({e})")

                # vector charts / diagrams: no image object exists, so render their area
                try:
                    if len(page.get_cdrawings()) >= 10:
                        for cr in page.cluster_drawings():
                            cr = cr & pr
                            area = abs(cr)
                            if (cr.width < 60 or cr.height < 60 or area < 0.03 * abs(pr) or area > 0.9 * abs(pr)
                                    or any(abs(cr & tr) > 0.5 * area for tr in table_rects)):
                                continue
                            inside = sum(1 for d in page.get_cdrawings() if pymupdf.Rect(d["rect"]) in cr + (-1, -1, 1, 1))
                            if inside < 10:
                                continue  # a frame or a few rules, not a figure
                            data = page.get_pixmap(clip=cr, dpi=150).tobytes("png")
                            name = save_asset(assets, data, "png")
                            items.append((cr, f"![Figure, page {pno}]({ASSET_TOKEN}/{name})", 0))
                            stats["images"] += 1
                except Exception as e:
                    warnings.append(f"p{pno}: figure render failed ({e})")

            ordered = _reading_order(items, pr.width)
            page_md = "\n\n".join(md for _, md, _ in ordered)
            page_md = _apply_links(page, page_md)
            for _, md, level in ordered:
                if level:
                    res["headings"].append((level, md.lstrip("# ").strip(), pno))

            # 4) completeness check against the raw text layer
            raw = clean(page.get_text("text"))
            miss = missing_lines(raw, page_md, page_hf)
            if miss:
                stats["recovered_lines"] += len(miss)
                page_md += "\n\n" + "\n".join(miss)

            # 5) pages that need OCR: scans, text drawn as outlines, broken font encodings
            textlen = len(norm(raw))
            img_area = sum(abs(pymupdf.Rect(i["bbox"]) & pr) for i in img_infos)
            page_area = abs(pr) or 1
            garbled = garbled_ratio(raw) > 0.2
            vector_ink = textlen < 10 and not img_area and _has_vector_ink(page)
            needs_full_ocr = garbled or (textlen < 10 and (img_area > 0 or vector_ink))
            if needs_full_ocr:
                why = "text uses a broken font encoding" if garbled else \
                      ("page is an image" if img_area else "text is drawn as vector shapes")
                if opts.get("ocr"):
                    try:
                        txt = _ocr_page_text(page, lang).strip()
                        if txt:
                            label = "_(OCR — original text layer is unreadable)_" if garbled else "_(OCR)_"
                            page_md = (page_md + "\n\n" if page_md else "") + label + "\n\n" + txt
                            stats["ocr_pages"] += 1
                        else:
                            page_md += f"\n\n_[{why[0].upper() + why[1:]}; OCR found no text on it.]_"
                    except Exception as e:
                        warnings.append(f"p{pno}: OCR failed ({e})")
                else:
                    warnings.append(f"p{pno}: {why}; re-run with --ocr to read it")
                    page_md += f"\n\n_[No readable text: {why}. Re-run with --ocr.]_"
            elif any(r_.width >= 80 and r_.height >= 20 for r_ in
                     (pymupdf.Rect(i["bbox"]) & pr for i in img_infos)) and (opts.get("ocr") or img_area / page_area >= 0.3):
                if opts.get("ocr"):
                    try:
                        extra = missing_lines(_ocr_page_text(page, lang, full=False), page_md, page_hf)
                        if extra:
                            page_md += "\n\n_(Text found in images by OCR)_\n\n" + "\n".join(extra)
                            stats["ocr_pages"] += 1
                    except Exception as e:
                        warnings.append(f"p{pno}: OCR failed ({e})")
                elif img_area / page_area >= 0.3:
                    warnings.append(f"p{pno}: large image(s) may contain text (run with --ocr)")

            # 6) comments, highlights, form fields
            extras = _annotations_md(page)
            if extras:
                page_md += "\n\n" + "\n".join(extras)

        except Exception as e:  # one bad page must never sink the file
            warnings.append(f"p{pno}: layout pass failed ({e}); plain text used")
            try:
                page_md = clean(page.get_text("text")).strip()
            except Exception as e2:
                page_md = f"_[Page could not be read: {e2}]_"
        stats["chars"] += len(page_md)
        heading = "#### Page" if nested else "### Page"
        anchor_html = "" if nested else f'<a id="{FILE_TOKEN}-p{pno}"></a>\n\n'
        parts.append(f"{anchor_html}{heading} {pno}\n\n{page_md.strip() or '_(blank page)_'}\n")

    for w in (pymupdf.TOOLS.mupdf_warnings() or "").splitlines():
        if "repair" in w.lower() and "repaired" not in " ".join(warnings):
            warnings.append("file was damaged; it was repaired automatically, check the text")
    doc.close()
    res["md"] = "\n".join(parts)
    res["hf"] = sorted(hf_removed.items())
    return res


def _attachments_md(doc, opts: dict, res: dict) -> list[str]:
    """Files embedded in the PDF: PDFs/PPTX are converted, text files inlined, others listed."""
    out = []
    try:
        count = doc.embfile_count()
    except Exception:
        return out
    for i in range(count):
        try:
            info = doc.embfile_info(i)
            name = info.get("filename") or info.get("name") or f"attachment-{i + 1}"
            data = doc.embfile_get(i)
        except Exception as e:
            res["warnings"].append(f"attachment {i + 1} unreadable ({e})")
            continue
        ext = Path(name).suffix.lower()
        body = ""
        try:
            if ext == ".pdf" and not opts.get("_depth"):
                sub = convert_pdf(data, dict(opts, _depth=1), nested=True)
                body = sub["md"]
                res["warnings"] += [f"attachment {name}: {w}" for w in sub["warnings"]]
            elif ext in (".pptx", ".pptm", ".ppsx") and not opts.get("_depth"):
                with tempfile.NamedTemporaryFile(suffix=ext, delete=False) as tf:
                    tf.write(data)
                try:
                    sub = convert_pptx(tf.name, dict(opts, _depth=1), nested=True)
                    body = sub["md"]
                finally:
                    os.unlink(tf.name)
            elif ext in (".txt", ".md", ".csv", ".json", ".xml", ".html", ".htm") and len(data) < 2_000_000:
                body = "```\n" + data.decode("utf-8", "replace").rstrip() + "\n```"
        except Exception as e:
            res["warnings"].append(f"attachment {name} failed ({e})")
        out.append(f"### Attachment: {clean(name)}\n\n_{len(data):,} bytes_\n\n{body}\n")
    return out


# --------------------------------------------------------------------------- #
# PPTX
# --------------------------------------------------------------------------- #
A_NS = "{http://schemas.openxmlformats.org/drawingml/2006/main}"


def _all_xml_text(element) -> list[str]:
    """Every <a:t> run under an XML element, grouped by paragraph."""
    paras = []
    for p in element.iter(f"{A_NS}p"):
        t = clean("".join(r.text or "" for r in p.iter(f"{A_NS}t"))).strip()
        if t:
            paras.append(t)
    return paras


def _text_frame_md(tf) -> list[str]:
    out = []
    for p in tf.paragraphs:
        parts = []
        for r in p.runs:
            t = r.text
            try:
                if r.hyperlink and r.hyperlink.address and t.strip():
                    t = f"[{t}]({r.hyperlink.address})"
            except Exception:
                pass
            parts.append(t)
        t = clean("".join(parts) or p.text).replace("\x0b", " ").strip()
        if t:
            out.append(("  " * (p.level or 0)) + "- " + t)
    return out


def _chart_md(chart) -> list[str]:
    try:
        title = chart.chart_title.text_frame.text if chart.has_title else ""
    except Exception:
        title = ""
    out = [f"**Chart{': ' + title if title else ''}**\n"]
    try:
        cats = [str(c) for c in chart.plots[0].categories]
        rows = [["Series"] + cats] + [[s.name] + [str(v) for v in s.values] for p in chart.plots for s in p.series]
        out.append(rows_to_md_table(rows))
    except Exception:
        pass
    return out


def _ocr_image(blob: bytes, ext: str, lang: str) -> str:
    import pymupdf
    with pymupdf.open(stream=blob, filetype=ext) as d:
        pg = d[0]
        return clean(pg.get_text("text", textpage=pg.get_textpage_ocr(full=True, dpi=300, language=lang))).strip()


def _shape_md(shape, stats, opts: dict, ctx: dict) -> list[str]:
    from pptx.enum.shapes import MSO_SHAPE_TYPE

    out: list[str] = []
    st = shape.shape_type
    if st == MSO_SHAPE_TYPE.GROUP:
        for s in sorted(shape.shapes, key=lambda s: (s.top or 0, s.left or 0)):
            out += _shape_md(s, stats, opts, ctx)
        return out
    if getattr(shape, "has_table", False) and shape.has_table:
        out.append(rows_to_md_table([[c.text for c in r.cells] for r in shape.table.rows]))
        stats["tables"] += 1
        return out
    if getattr(shape, "has_chart", False) and shape.has_chart:
        return _chart_md(shape.chart)
    if shape.has_text_frame:
        out += _text_frame_md(shape.text_frame)
    elif st == MSO_SHAPE_TYPE.PICTURE or shape.__class__.__name__ == "Picture":
        descr = shape._element.xpath("./p:nvPicPr/p:cNvPr/@descr")
        alt = clean(descr[0]).strip() if descr else ""
        try:
            img = shape.image
            w, h = img.size
        except Exception:
            img, w, h = None, 0, 0
        if img is not None and opts.get("images") and opts.get("assets_dir") and w * h >= 48 * 48:
            name = save_asset(opts["assets_dir"], img.blob, img.ext)
            out.append(f"![{alt or 'Image'}]({ASSET_TOKEN}/{name})")
            stats["images"] += 1
        if alt:
            out.append(f"_[Image: {alt}]_")
        if img is not None and w * h >= 150 * 150:  # ignore icons and bullets
            if opts.get("ocr"):
                try:
                    txt = _ocr_image(img.blob, img.ext, opts.get("ocr_lang", "eng"))
                    if txt:
                        out.append("_(Text in image, by OCR)_\n\n" + txt)
                        stats["ocr_pages"] += 1
                except Exception as e:
                    ctx["warnings"].append(f"OCR failed: {e}")
            else:
                ctx["unread_pictures"] += 1
    else:  # SmartArt, OLE, other graphic frames → any text in their XML
        out += ["- " + t for t in _all_xml_text(shape._element)]
    return out


def convert_pptx(path: str, opts: dict, nested: bool = False) -> dict:
    from pptx import Presentation

    res = new_result()
    warnings, stats, parts = res["warnings"], res["stats"], []
    ctx = {"warnings": warnings, "unread_pictures": 0}
    prs = Presentation(path)
    cp = prs.core_properties
    res["meta"] = {k: clean(str(v)) for k, v in
                   (("title", cp.title), ("author", cp.author), ("subject", cp.subject),
                    ("keywords", cp.keywords), ("created", cp.created)) if v}

    for i, slide in enumerate(prs.slides, 1):
        stats["units"] += 1
        try:
            hidden = slide._element.get("show") == "0"
            title_shape = slide.shapes.title
            title = clean(title_shape.text).strip().replace("\n", " ").replace("\x0b", " ") \
                if title_shape is not None and title_shape.has_text_frame else ""
            lines: list[str] = []

            for shape in sorted(slide.shapes, key=lambda s: (s.top or 0, s.left or 0)):
                if title_shape is not None and shape.shape_id == title_shape.shape_id:
                    continue
                try:
                    md = _shape_md(shape, stats, opts, ctx)
                except Exception as e:
                    warnings.append(f"slide {i}: shape '{shape.name}' failed ({e})")
                    md = ["- " + t for t in _all_xml_text(shape._element)]
                if md:
                    lines.append("\n".join(md))

            slide_md = "\n\n".join(lines)

            # SmartArt text lives in a separate diagram part
            for rel in slide.part.rels.values():
                if rel.reltype.endswith("/diagramData"):
                    try:
                        from lxml import etree
                        dtexts = _all_xml_text(etree.fromstring(rel.target_part.blob))
                        if dtexts:
                            slide_md += "\n\n**Diagram:**\n" + "\n".join("- " + t for t in dtexts)
                    except Exception as e:
                        warnings.append(f"slide {i}: SmartArt read failed ({e})")

            # completeness check vs every text run in the slide XML
            miss = missing_lines("\n".join(_all_xml_text(slide._element)), title + "\n" + slide_md)
            if miss:
                stats["recovered_lines"] += len(miss)
                slide_md += "\n\n" + "\n".join(miss)

            if slide.has_notes_slide and slide.notes_slide.notes_text_frame is not None:
                notes = clean(slide.notes_slide.notes_text_frame.text).strip()
                if notes:
                    slide_md += "\n\n> **Speaker notes:**\n" + "\n".join("> " + l for l in notes.splitlines())

            hashes = "####" if nested else "###"
            head = f"{hashes} Slide {i}" + (f": {title}" if title else "") + (" _(hidden)_" if hidden else "")
            anchor_html = "" if nested else f'<a id="{FILE_TOKEN}-s{i}"></a>\n\n'
            res["headings"].append((1, title or f"Slide {i}", i))
            stats["chars"] += len(slide_md) + len(title)
        except Exception as e:
            warnings.append(f"slide {i}: failed ({e}); raw text used")
            slide_md = "\n".join(_all_xml_text(slide._element)) or f"_[Slide could not be read: {e}]_"
            head = f"{'####' if nested else '###'} Slide {i}"
            anchor_html = "" if nested else f'<a id="{FILE_TOKEN}-s{i}"></a>\n\n'
        parts.append(f"{anchor_html}{head}\n\n{slide_md.strip() or '_(no text on this slide)_'}\n")

    if ctx["unread_pictures"]:
        warnings.append(f"{ctx['unread_pictures']} picture(s) not read; re-run with --ocr if they contain text")
    res["md"] = "\n".join(parts)
    return res


# --------------------------------------------------------------------------- #
# driver
# --------------------------------------------------------------------------- #
PDF_CHUNK = 20  # pages per parallel work item


def _sum_pairs(lists) -> dict:
    tot: dict = {}
    for lst in lists:
        for k, v in lst:
            tot[k] = tot.get(k, 0) + v
    return tot


def merge_chunks(chunks: list[dict]) -> dict:
    if len(chunks) == 1:
        return chunks[0]
    first = chunks[0]
    return {"md": "\n".join(c["md"] for c in chunks),
            "warnings": list(dict.fromkeys(w for c in chunks for w in c["warnings"])),
            "stats": {k: sum(c["stats"].get(k, 0) for c in chunks) for k in EMPTY_STATS},
            "bookmarks": first["bookmarks"], "meta": first["meta"], "attachments": first.get("attachments", ""),
            "hf": sorted(_sum_pairs(c["hf"] for c in chunks).items()),
            "headings": [h for c in chunks for h in c["headings"]]}


def convert_one(path: str, opts: dict, start: int = 0, end: int | None = None, hf=None) -> dict:
    try:
        if path.lower().endswith(".pdf"):
            return convert_pdf(path, opts, start, end, hf)
        return convert_pptx(path, opts)
    except Exception as e:
        return new_result(f"_Failed to read this file: {e}_\n", [f"FAILED: {e}"])


def cache_key(p: Path, opts: dict) -> str:
    st = p.stat()
    o = {k: v for k, v in opts.items() if k != "assets_dir"}
    o["passwords"] = hashlib.sha1("\0".join(o.get("passwords") or []).encode()).hexdigest()
    return hashlib.sha1(f"{CACHE_VERSION}|{p.resolve()}|{st.st_size}|{st.st_mtime_ns}|"
                        f"{json.dumps(o, sort_keys=True)}".encode()).hexdigest()


def outline_md(res: dict, file_anchor: str, is_pdf: bool, limit: int = 150) -> list[str]:
    if is_pdf and res.get("bookmarks"):
        entries = [(lvl, t, f"#{file_anchor}-p{pg}" if pg > 0 else f"#{file_anchor}") for lvl, t, pg in res["bookmarks"]]
    elif is_pdf:
        entries = [(lvl, t, f"#{file_anchor}-p{pg}") for lvl, t, pg in res.get("headings", [])]
    else:
        entries = [(1, f"{n}. {t}" if not t.startswith("Slide ") else t, f"#{file_anchor}-s{n}")
                   for _, t, n in res.get("headings", [])]
    lines = [f"{'  ' * lvl}- [{t.replace('[', '(').replace(']', ')')}]({a})"
             for lvl, t, a in entries[:limit] if t]
    if len(entries) > limit:
        lines.append(f"  - _… {len(entries) - limit} more_")
    return lines


def yaml_str(s) -> str:
    return json.dumps(str(s), ensure_ascii=False)


class ConversionError(Exception):
    """Raised by convert() for problems with the request itself (bad path, missing Tesseract…)."""

    def __init__(self, message: str, exit_code: int = 2):
        super().__init__(message)
        self.exit_code = exit_code


def default_cache_dir() -> Path:
    if sys.platform == "darwin":
        base = Path.home() / "Library" / "Caches"
    elif os.name == "nt":
        base = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData" / "Local"))
    else:
        base = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    return base / "docs2md"


def prune_cache(cache_dir: Path, max_age_days: int = 60) -> None:
    """Drop cache entries and images not used for max_age_days (keeps the cache bounded)."""
    cutoff = time.time() - max_age_days * 86400
    for sub in (cache_dir, cache_dir / "assets"):
        if sub.is_dir():
            for f in sub.iterdir():
                try:
                    if f.is_file() and f.stat().st_mtime < cutoff:
                        f.unlink()
                except OSError:
                    pass


def _collect(inputs, recursive: bool, exclude_dir: Path | None):
    """[(path, display_name)] of supported files and the list of legacy files, from files and folders."""
    roots = [Path(i).expanduser().resolve() for i in inputs]
    for r in roots:
        if not r.exists():
            raise ConversionError(f"Not found: {r}")
    multi = len(roots) > 1
    found, legacy, seen = [], [], set()
    for root in roots:
        if root.is_file():
            cands = [(root, root.name)]
        else:
            walker = root.rglob("*") if recursive else root.glob("*")
            cands = []
            for p in walker:
                if not p.is_file() or ".docs2md_cache" in p.parts or (exclude_dir and exclude_dir in p.parents):
                    continue
                rel = str(p.relative_to(root))
                cands.append((p, f"{root.name}/{rel}" if multi else rel))
        for p, rel in cands:
            if p in seen or p.name.startswith(("~$", "._")):
                continue
            seen.add(p)
            ext = p.suffix.lower()
            if ext in SUPPORTED:
                found.append((p, rel))
            elif ext in (".ppt", ".pps"):
                legacy.append(rel)
    found.sort(key=lambda t: t[1].lower())
    return found, sorted(legacy), roots


def _file_status(res: dict) -> str:
    w = res["warnings"]
    if any(x.startswith("FAILED") for x in w):
        return "failed"
    if any(x.startswith("password-protected") for x in w):
        return "password_required"
    return "ok_with_warnings" if w else "ok"


def convert(inputs, output=None, *, title: str | None = None, recursive: bool = True,
            images: bool = False, embed_images: bool = False, ocr: bool = False, ocr_lang: str = "eng",
            passwords=(), keep_headers: bool = False, tables: bool = True, workers: int | None = None,
            cache_dir=None, use_cache: bool = True, log=None, progress=None) -> dict:
    """Convert PDFs/PPTX (files and/or folders) into one Markdown document.

    inputs     path or list of paths (files or folders)
    output     .md path to write; None = don't write, the Markdown is returned in result["markdown"]
    log        callable(str) for human-readable progress lines (default: silent)
    progress   callable(done_parts, total_parts) for progress bars
    Returns the report dict (see INTEGRATION.md). Raises ConversionError for invalid requests.
    """
    log = log or (lambda _m: None)
    if isinstance(inputs, (str, os.PathLike)):
        inputs = [inputs]
    if not inputs:
        raise ConversionError("No input given")
    images = images or embed_images
    if ocr and not shutil.which("tesseract"):
        raise ConversionError("OCR needs Tesseract (macOS: brew install tesseract)")
    out_path = Path(output).expanduser().resolve() if output else None
    if images and not embed_images and out_path is None:
        raise ConversionError("Linked images need an output path; use embed_images instead")
    assets_out = out_path.parent / f"{out_path.stem}_assets" if out_path else None

    found, legacy, roots = _collect(inputs, recursive, assets_out)
    if not found:
        raise ConversionError("No PDF or PowerPoint files found", exit_code=1)
    files = [p for p, _ in found]
    rels = [r for _, r in found]
    if title is None:
        title = (roots[0].name if len(roots) == 1 and roots[0].is_dir() else "Documents") + " — combined documents"

    cache_dir = Path(cache_dir).expanduser() if cache_dir else default_cache_dir()
    tmp_stage = None
    if use_cache:
        cache_dir.mkdir(parents=True, exist_ok=True)
        prune_cache(cache_dir)
        stage = cache_dir / "assets"
    else:
        tmp_stage = tempfile.mkdtemp(prefix="docs2md_")
        stage = Path(tmp_stage)
    opts = {"ocr": ocr, "ocr_lang": ocr_lang, "tables": tables, "images": images,
            "passwords": list(passwords or []), "keep_headers": keep_headers, "assets_dir": str(stage)}
    workers = max(1, workers or (os.cpu_count() or 2) // 2)

    t0 = time.perf_counter()
    results: dict[Path, dict] = {}
    todo: list[Path] = []
    for p in files:
        cf = cache_dir / (cache_key(p, opts) + ".json")
        if use_cache and cf.exists():
            try:
                results[p] = json.loads(cf.read_text("utf-8"))
                os.utime(cf)  # mark as recently used for pruning
                continue
            except Exception:
                pass
        todo.append(p)
    rel_of = dict(zip(files, rels))
    log(f"{len(files)} files ({len(files) - len(todo)} cached), {len(todo)} to convert on {workers} workers…")

    if todo:
        pool = ProcessPoolExecutor(max_workers=workers) if workers > 1 else None
        submit = pool.submit if pool else (lambda fn, *a: _Done(fn(*a)))
        try:
            pdfs = [p for p in todo if p.suffix.lower() == ".pdf"]
            info = {p: f.result() for p, f in [(p, submit(analyze_pdf, str(p), opts["passwords"])) for p in pdfs]}
            jobs = []
            for p in todo:
                n_pages = info.get(p, {}).get("pages", 0)
                rng = [(a, a + PDF_CHUNK) for a in range(0, n_pages, PDF_CHUNK)] if n_pages > PDF_CHUNK else [(0, None)]
                hf = [] if keep_headers or p not in info else info[p]["hf"]
                jobs += [(p, i, a, b, hf) for i, (a, b) in enumerate(rng)]
            pending = {p: [None] * sum(1 for j in jobs if j[0] == p) for p in todo}
            futs = {submit(convert_one, str(p), opts, a, b, hf): (p, i) for p, i, a, b, hf in jobs}
            done = n = 0
            for f in (as_completed(futs) if pool else list(futs)):
                p, i = futs[f]
                pending[p][i] = f.result()
                done += 1
                if progress:
                    progress(done, len(jobs))
                if any(c is None for c in pending[p]):
                    continue
                n += 1
                res = results[p] = merge_chunks(pending[p])
                log(f"  [{n}/{len(todo)}] {rel_of[p]}  ({res['stats']['units']} pages/slides)")
                if use_cache and _file_status(res) not in ("failed",):
                    (cache_dir / (cache_key(p, opts) + ".json")).write_text(json.dumps(res), "utf-8")
        finally:
            if pool:
                pool.shutdown()

    # ---------- assemble ----------
    anchors: dict[Path, str] = {}
    for p, rel in zip(files, rels):
        a = base = anchor(rel)
        k = 2
        while a in anchors.values():
            a, k = f"{base}-{k}", k + 1
        anchors[p] = a

    n_pages = sum(results[p]["stats"]["units"] for p in files if p.suffix.lower() == ".pdf")
    n_slides = sum(results[p]["stats"]["units"] for p in files if p.suffix.lower() != ".pdf")
    words = sum(len(re.findall(r"\w+", results[p]["md"])) for p in files)
    out = ["---",
           f"title: {yaml_str(title)}",
           f"sources: [{', '.join(yaml_str(r) for r in roots)}]",
           f"generated: {yaml_str(time.strftime('%Y-%m-%dT%H:%M:%S%z'))}",
           f"files: {len(files)}", f"pdf_pages: {n_pages}", f"slides: {n_slides}", f"words: {words}",
           f"generator: {yaml_str('docs2md ' + __version__)}", "---", "",
           f"# {title}\n",
           f"{len(files)} file{'s' if len(files) != 1 else ''} · {n_pages} PDF pages · {n_slides} slides · "
           f"about {words:,} words. Each file has its own section below; every page and slide has its own "
           f"heading and link target. An [extraction report](#extraction-report) at the end lists anything "
           f"that needs attention.\n",
           "## Contents\n"]
    for idx, (p, rel) in enumerate(zip(files, rels), 1):
        r, is_pdf = results[p], p.suffix.lower() == ".pdf"
        nu = r["stats"]["units"]
        unit = ("page" if is_pdf else "slide") + ("s" if nu != 1 else "")
        nt = r["stats"]["tables"]
        extra = f" · {nt} table{'s' if nt != 1 else ''}" if nt else ""
        out.append(f"{idx}. [{rel}](#{anchors[p]}) — {nu} {unit}{extra}")
        out += outline_md(r, anchors[p], is_pdf)
    out.append("")

    for p, rel in zip(files, rels):
        r = results[p]
        st = p.stat()
        out.append(f'<a id="{anchors[p]}"></a>\n\n## {rel}\n')
        facts = [("Type", p.suffix.lstrip(".").upper()),
                 ("Pages" if p.suffix.lower() == ".pdf" else "Slides", r["stats"]["units"]),
                 ("Size", f"{st.st_size / 1024:,.0f} KB"),
                 ("Modified", time.strftime("%Y-%m-%d", time.localtime(st.st_mtime)))]
        facts += [(k.replace("creationDate", "created").title(), v) for k, v in r.get("meta", {}).items()]
        out.append(rows_to_md_table([["", ""]] + [[f"**{k}**", v] for k, v in facts]) + "\n")
        if r.get("hf"):
            out.append("> **Running header/footer** — repeated on most pages, shown once here and removed from "
                       "the page text (numbers vary per page):\n" +
                       "\n".join(f"> - `{s}` (removed from {c} page{'s' if c != 1 else ''})" for s, c in r["hf"]) + "\n")
        out.append(r["md"].replace(FILE_TOKEN, anchors[p]))
        if r.get("attachments"):
            out.append(r["attachments"].replace(FILE_TOKEN, anchors[p]))
        out.append("\n---\n")

    out.append('<a id="extraction-report"></a>\n\n## Extraction report\n')
    rows = [["File", "Pages/slides", "Tables", "Images", "Recovered lines", "OCR", "Warnings"]]
    all_warn = []
    for p, rel in zip(files, rels):
        s, w = results[p]["stats"], results[p]["warnings"]
        rows.append([f"[{rel}](#{anchors[p]})", s["units"], s["tables"], s.get("images", 0),
                     s["recovered_lines"], s["ocr_pages"], len(w)])
        all_warn += [f"- **{rel}**: {x}" for x in w]
    out.append(rows_to_md_table(rows) + "\n")
    out.append("_Recovered lines_ = text the completeness check found in the file's raw text layer that the "
               "layout pass missed; it is appended to the end of that page or slide.\n")
    if all_warn:
        out.append("**Warnings**\n\n" + "\n".join(all_warn) + "\n")
    if legacy:
        out.append("**Not converted (old .ppt format — open and save as .pptx first):**\n\n"
                   + "\n".join(f"- {r}" for r in legacy) + "\n")
    text = "\n".join(out)

    # ---------- images ----------
    used = sorted(set(re.findall(re.escape(ASSET_TOKEN) + r"/([0-9a-f]{16}\.\w+)", text)))
    missing_imgs = [n for n in used if not (stage / n).exists()]
    if used and embed_images:
        import base64
        mime = {"jpg": "jpeg", "tif": "tiff"}
        for name in used:
            src = stage / name
            if src.exists():
                ext = name.rsplit(".", 1)[-1]
                uri = f"data:image/{mime.get(ext, ext)};base64," + base64.b64encode(src.read_bytes()).decode()
                text = text.replace(f"{ASSET_TOKEN}/{name}", uri)
    elif used:
        assets_out.mkdir(parents=True, exist_ok=True)
        for name in used:
            src = stage / name
            if src.exists():
                os.utime(src)
                if not (assets_out / name).exists():
                    shutil.copy2(src, assets_out / name)
    if assets_out is not None:
        text = text.replace(ASSET_TOKEN, quote(assets_out.name))
    if tmp_stage:
        shutil.rmtree(tmp_stage, ignore_errors=True)

    if out_path:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_out = out_path.with_name(out_path.name + ".tmp")
        tmp_out.write_text(text, "utf-8")
        os.replace(tmp_out, out_path)  # atomic: readers never see a half-written file

    # ---------- machine-readable report ----------
    file_reports = []
    for p, rel in zip(files, rels):
        r = results[p]
        file_reports.append({"path": str(p), "name": rel, "type": p.suffix.lstrip(".").lower(),
                             "status": _file_status(r), "anchor": anchors[p], **r["stats"],
                             "warnings": r["warnings"]})
    totals = {k: sum(f[k] for f in file_reports) for k in EMPTY_STATS}
    totals.update(files=len(files), pdf_pages=n_pages, slides=n_slides, words=words,
                  warnings=sum(len(f["warnings"]) for f in file_reports),
                  failed=sum(f["status"] == "failed" for f in file_reports),
                  password_required=sum(f["status"] == "password_required" for f in file_reports))
    report = {"docs2md_version": __version__, "output": str(out_path) if out_path else None, "title": title,
              "files": file_reports, "skipped_legacy": legacy, "totals": totals,
              "images": {"count": len(used), "mode": "embedded" if embed_images else ("linked" if used else "none"),
                         "assets_dir": str(assets_out) if used and not embed_images else None,
                         "missing": len(missing_imgs)},
              "seconds": round(time.perf_counter() - t0, 2)}
    if out_path is None:
        report["markdown"] = text
    log(f"Done: {len(files)} files, {n_pages + n_slides} pages/slides, {words:,} words, "
        f"{report['seconds']}s" + (f", {totals['warnings']} warning(s)" if totals["warnings"] else ""))
    return report


class _Done:
    """Stand-in for a Future when running without a process pool (workers=1)."""

    def __init__(self, value):
        self._v = value

    def result(self):
        return self._v


EXIT_OK, EXIT_NO_FILES, EXIT_USAGE, EXIT_SOME_FAILED = 0, 1, 2, 3


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        prog="docs2md", description="Merge PDFs and PowerPoints (files and/or folders) into one Markdown file.",
        epilog="Exit codes: 0 ok · 1 no PDF/PPTX found · 2 invalid request · 3 done, but some files failed "
               "or need a password (see the report).")
    ap.add_argument("inputs", nargs="+", type=Path, help="folders and/or .pdf/.pptx files")
    ap.add_argument("-o", "--output", help="output .md path, or '-' for stdout "
                                           "(default: <folder>/<folder-name>_combined.md for one folder)")
    ap.add_argument("--json", action="store_true", help="print the JSON report to stdout (logs go to stderr)")
    ap.add_argument("--report", type=Path, help="also write the JSON report to this file")
    ap.add_argument("-q", "--quiet", action="store_true", help="no progress output")
    ap.add_argument("--title", help="document title (default: from the folder name)")
    ap.add_argument("--no-recursive", action="store_true", help="only the top folder, not subfolders")
    ap.add_argument("--images", action="store_true", help="save pictures/figures into <output>_assets/ and link them")
    ap.add_argument("--embed-images", action="store_true", help="embed pictures inside the .md (one self-contained file)")
    ap.add_argument("--ocr", action="store_true", help="read text in scans, pictures and broken-font pages (needs Tesseract)")
    ap.add_argument("--ocr-lang", default="eng", help="Tesseract language(s), e.g. eng, deu, eng+fra (default eng)")
    ap.add_argument("--password", action="append", default=[], help="password to try on protected PDFs (repeatable)")
    ap.add_argument("--keep-headers", action="store_true", help="keep running headers/footers on every page")
    ap.add_argument("--no-tables", action="store_true", help="fastest: skip PDF table layout (text still captured)")
    ap.add_argument("--workers", type=int, help="parallel processes (default: half the CPU cores)")
    ap.add_argument("--cache-dir", type=Path, help=f"cache location (default: {default_cache_dir()})")
    ap.add_argument("--no-cache", action="store_true", help="don't read or write the cache")
    ap.add_argument("--version", action="version", version=f"docs2md {__version__}")
    args = ap.parse_args(argv)

    to_stdout = args.output == "-"
    if to_stdout and args.json:
        print("docs2md: --json cannot be combined with -o - (use --report FILE instead)", file=sys.stderr)
        return EXIT_USAGE
    output = None if to_stdout else args.output
    if output is None and not to_stdout:
        first = args.inputs[0].expanduser().resolve()
        if len(args.inputs) == 1 and first.is_dir():
            output = first / f"{first.name}_combined.md"
        else:
            output = Path.cwd() / "combined.md"

    tty = sys.stderr.isatty() and not args.quiet
    log = (lambda m: print(("\r" if tty else "") + m + (" " * 20 if tty else ""), file=sys.stderr, flush=True)) \
        if not args.quiet else None
    t_start = time.perf_counter()

    def progress(done, total):
        if tty:
            el = time.perf_counter() - t_start
            print(f"\r  {done}/{total} parts · {el:.0f}s elapsed · ~{el / done * (total - done):.0f}s left   ",
                  end="", file=sys.stderr, flush=True)

    try:
        report = convert(args.inputs, output, title=args.title, recursive=not args.no_recursive,
                         images=args.images, embed_images=args.embed_images, ocr=args.ocr, ocr_lang=args.ocr_lang,
                         passwords=args.password, keep_headers=args.keep_headers, tables=not args.no_tables,
                         workers=args.workers, cache_dir=args.cache_dir, use_cache=not args.no_cache,
                         log=log, progress=progress)
    except ConversionError as e:
        if args.json:
            print(json.dumps({"docs2md_version": __version__, "error": str(e), "exit_code": e.exit_code}))
        print(f"docs2md: {e}", file=sys.stderr)
        return e.exit_code

    md = report.pop("markdown", None)
    if to_stdout:
        sys.stdout.write(md)
        sys.stdout.flush()
    if args.report:
        args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False), "utf-8")
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    elif not to_stdout and not args.quiet:
        t = report["totals"]
        print(f"\nWrote {report['output']}", file=sys.stderr)
        if report["images"]["count"]:
            print(f"  {report['images']['count']} images ({report['images']['mode']})", file=sys.stderr)
        if t["warnings"]:
            print(f"  {t['warnings']} warning(s) — see 'Extraction report' at the end of the file.", file=sys.stderr)
        if report["skipped_legacy"]:
            print(f"  {len(report['skipped_legacy'])} legacy .ppt file(s) skipped — save them as .pptx.",
                  file=sys.stderr)
    return EXIT_SOME_FAILED if report["totals"]["failed"] or report["totals"]["password_required"] else EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
