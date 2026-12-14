# Using docs2md from another application

docs2md is a single Python module, `docs2md.py`, with a command-line interface. There are three ways to call it.

## 1. Command line (any language)

```bash
docs2md <folder-or-file> [more…] -o result.md --json -q
```

**What comes back:**
- **stdout:** only the JSON report (below), when `--json` is given. Progress text goes to stderr; `-q` silences it.
- **The Markdown itself:** use `-o -` to get it on stdout instead of a file. You can't combine this with `--json`; use `--report report.json` to get the report as a file instead.
- **Output file:** written atomically (to a temporary file, then renamed), so a reader never sees a half-written file.

| Exit code | Meaning |
|---|---|
| `0` | Every file converted |
| `1` | No PDF or PowerPoint files found |
| `2` | Invalid request: path not found, bad flags, or `--ocr` without Tesseract |
| `3` | Finished and the output was written, but at least one file failed or needs a password. Check `files[].status` |

With `--json`, errors with exit code 1 or 2 also print `{"error": "...", "exit_code": N}` to stdout.

**Options a host app usually wants:**

| Option | Use |
|---|---|
| `--embed-images` | One self-contained `.md`, with no folder next to it |
| `--images` | Pictures go in `<output>_assets/` next to the `.md` |
| `--ocr --ocr-lang eng` | Reads scans and pictures. Needs the `tesseract` binary on the PATH |
| `--password PW` | Password to try on protected PDFs. Repeatable |
| `--no-tables` | About 6× faster on table-heavy PDFs. Table text is kept as plain lines |
| `--workers N` | Number of processes. Use `1` to stay in a single process |
| `--cache-dir DIR` / `--no-cache` | Cache location. The default is the OS user cache, e.g. `~/Library/Caches/docs2md` |
| `--title "…"` | Title for the document |

## 2. Python

```python
import docs2md

report = docs2md.convert(
    ["/path/to/folder", "/path/to/extra.pdf"],
    output=None,              # None → Markdown is returned in report["markdown"]
    embed_images=True, ocr=False, passwords=["secret"],
    workers=4,                # 1 = no subprocesses
    log=print,                # optional: progress lines
    progress=lambda done, total: ...,  # optional: progress bar
)
markdown = report["markdown"]
```

**Errors:** `docs2md.ConversionError` is raised for invalid requests. Its `.exit_code` is 1 or 2, matching the table above. A problem with a single document never raises: it's reported in `files[].status` and `files[].warnings`.

**Processes:** with `workers > 1`, docs2md starts worker processes. In a script, call it under `if __name__ == "__main__":`, as with any `multiprocessing` code.

## 3. Mac app

`Docs to Markdown.app` is for people, not for programs. It wraps the same tool with a folder picker and drag-and-drop.

## JSON report

```jsonc
{
  "docs2md_version": "1.0.0",
  "output": "/abs/path/result.md",          // null when the Markdown was returned / sent to stdout
  "title": "Reports — combined documents",
  "files": [
    {
      "path": "/abs/path/a.pdf", "name": "a.pdf", "type": "pdf",
      "status": "ok",          // ok | ok_with_warnings | password_required | failed
      "anchor": "a-pdf",       // link target in the Markdown: #a-pdf, pages #a-pdf-p3, slides #deck-pptx-s2
      "units": 12,             // pages or slides
      "chars": 30411, "tables": 2, "images": 3, "ocr_pages": 0, "recovered_lines": 0,
      "warnings": ["p4: page is an image; re-run with --ocr to read it"]
    }
  ],
  "skipped_legacy": ["old.ppt"],
  "totals": { "files": 1, "pdf_pages": 12, "slides": 0, "words": 5120, "tables": 2, "images": 3,
              "ocr_pages": 0, "recovered_lines": 0, "warnings": 1, "failed": 0, "password_required": 0,
              "units": 12, "chars": 30411 },
  "images": { "count": 3, "mode": "embedded", "assets_dir": null, "missing": 0 },
  "seconds": 1.42
}
```

`files` is sorted by name. The same input and options always give the same Markdown; only the `generated:` line in the front matter changes.

## Markdown layout (stable)

```
---                      YAML front matter: title, sources, generated, files, pdf_pages, slides, words, generator
# <title>
## Contents              numbered list of files, each with its outline (bookmarks / headings / slide titles)
<a id="FILE"></a>
## <relative/path.pdf>   facts table, then each page:
<a id="FILE-p1"></a>
### Page 1               (#### / ##### = headings detected inside the page)
…
<a id="FILE-s1"></a>
### Slide 1: Title       speaker notes as a > quote
---                      between files
## Extraction report     per-file table + warnings
```

## Installing

```bash
pip install .
```

This installs the `docs2md` command and the Python module. It needs Python 3.10 or newer. The dependencies are PyMuPDF and python-pptx, both with prebuilt wheels for macOS, Windows and Linux. OCR also needs Tesseract (`brew install tesseract` / `apt install tesseract-ocr`).

Tested with Python 3.12, PyMuPDF 2.2, python-pptx 1.0.2 and Tesseract 5.5.5 on macOS.

## Untrusted files

PDFs and PowerPoints are parsed with PyMuPDF/MuPDF and python-pptx/lxml. Attachments are followed only one level deep. If you process files from unknown sources on a server, run docs2md in a sandbox or container with a time limit, as you would any document parser.
