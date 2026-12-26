# ZimKit

Lantern's library core: libzim (with Xapian full-text search) behind a small C API
(`Sources/ZimCore/include/zimkit.h`), and `lantern-zim`, the Mac's helper over it. The bridge
(`Bridge/mcp.go`, `Bridge/library.go`) runs the helper as a child and serves its answers to paired
devices; iPhone and iPad will link ZimCore directly.

- libzim is our own pinned build (`scripts/fetch-libzim.sh`, into `Vendor/libzim`), built with
  `USE_MMAP=false` and `USE_BUFFER_HEADER=false`: nothing is memory-mapped, so a drive pulled
  mid-read fails a call instead of crashing, and archive indexes aren't copied into memory.
- A drive pulled or mounted again leaves an open archive's descriptors dead: a `search` or `read`
  that fails with an I/O error (EIO, EBADF, ENXIO, ENODEV, ESTALE) opens the folder again with
  nothing kept, once, and runs again; a folder gone closes every archive.
- Searches run one at a time (libzim's ICU transliterator and Xapian's stemmers are shared, and
  two at once corrupted the heap); reads run in parallel. Every C++ exception is caught at the C
  API, and a null library is an error object, not a crash. An archive without a full-text index never reaches the merged searcher.
- Smoke test against a real folder (read-only; fails if it changes): `python3 smoke.py <folder>`.

## The protocol (version 1)

- **Transport**: newline-delimited JSON-RPC 2.0 on stdin/stdout, UTF-8, one message per line;
  stderr is a log for `library.log`. Requests run concurrently (8 workers); answers come back in
  any order, matched by `id`. Nothing but answers is written to stdout. `mcp.go`'s client works
  as it is (`call(ctx, method, params)` for the methods below; `initialize` and `ping` as now).
- **Start**: `lantern-zim [--folder <path>]` (the folder is opened before the first request is
  read, as `open` would; without it, call `open`). No environment is read. Nothing is written
  anywhere: no cache, no index, no file beside the ZIMs.
- **Stop**: stdin closed → exits at once (in-flight requests dropped), code 0. Measured < 0.1 s.
- Notifications are ignored, `notifications/cancelled` included (a running libzim call can't be
  stopped; a queued one is skipped). A request with an unknown method is `-32601`.

| method | params | result |
|---|---|---|
| `initialize` | anything | `{"protocolVersion": "2025-06-18", "serverInfo": {"name": "lantern-zim", "version": "1.0.0"}, "capabilities": {}, "protocol": 1, "libzim": "9.8.2"}`. Check `serverInfo.name` and `protocol == 1`. `notifications/initialized` is accepted and ignored. |
| `ping` | none | `{}` |
| `open` | `{"folder": "/Users/…/Offline", "settle": 60}` | the **library** (below). Lists the folder's top-level `*.zim` again: archives already open with the same path, device, inode, size and mtime are kept, new ones opened, gone ones dropped. A file modified less than `settle` seconds ago (default 60; 0 to take everything) isn't opened: it's in `waiting`; one dated in the future has settled. A folder missing or refused closes every archive before the error (then `search`/`read` are `not_open` until an `open` works). Safe while searches run (they finish on the library they started with). Call it at start and for every recheck. |
| `sources` | none | the library from the last `open` (no rescan) |
| `search` | `{"query": "frostbite treatment", "limit": 5, "excerpt": 500}`; with `"source": "<id>"`, only that archive | `{"results": [{"id", "title", "source", "source_id", "excerpt", "score"}], "searched": 11, "ms": 23}` |
| `read` | `{"id": "wikipedia_en_medicine/Frostbite", "section": "Treatment", "length": 8000}` | `{"id", "title", "source", "source_id", "text", "sections": ["Signs and symptoms", …], "section": "Treatment", "section_found": true, "total": 26782}` |
| `health` | none | `{"ok": true, "version": "1.0.0", "libzim": "9.8.2", "folder": "/…" or null, "open": 12, "rss": 41943040, "uptime": 812, "busy": 0}` |

**The library** (`open`, `sources`):

```json
{"folder": "/Users/…/Offline", "ms": 31, "waiting": [],
 "sources": [
  {"id": "wikivet.net_en_all", "file": "wikivet.net_en_all_maxi_2026-07a.zim",
   "title": "WikiVet", "description": "…", "language": "eng", "pages": 7034,
   "bytes": 56980345, "date": "2026-07-14", "mtime": 1764416640,
   "search": "full", "searched": true},
  {"id": "wikipedia_en_all", "file": "wikipedia_en_all_nopic_2026-06.zim", "title": "Wikipedia",
   "…": "…", "search": "full", "searched": false, "duplicate": true},
  {"id": "broken", "file": "broken.zim", "title": "broken", "bytes": 1234, "mtime": 0,
   "search": "none", "searched": false, "error": "…"}]}
```

- `id`: the `Name` metadata, else the file name without `.zim` and its trailing `_YYYY-MM[x]`.
- One active archive per `id`: the newest `Date`, on a tie the smaller file. The others are
  `"searched": false, "duplicate": true` (older copies, never searched or read; they stay open
  only as handles). `search`: `"full"` (a full-text index), `"titles"` (none: found by title
  only, e.g. Gutenberg) or `"none"` (unreadable: `error` says why).
- Order: active sources by `pages`, fewest first (specialist first, as section 5 shows them),
  each older copy right after its active edition, unreadable files last.
- `pages` is libzim's article count (front articles); `date` is the `Date` metadata as written.
- Devices must not get `folder` or `file`: the bridge strips them (section 7).

**search**: `query` required (1–500 characters, else `-32602`); `limit` 1–20 (default 5);
`excerpt` 50–2000 characters (default 500). How it ranks:
1. One libzim `zim::Searcher` over every active `"full"` archive at once (never a `"titles"` one:
   it throws), 20 hits, with Xapian's scores (relative: the best is 100).
2. Near-ties go to the smaller archive: hits are bucketed by score in steps of 3 and, within a
   bucket, ordered by the archive's page count, fewest first.
3. Dedupe by title (case-folded): a title keeps the position of its best hit, with the copy from
   the smallest archive ("Frostbite" from WikiMed, not Wikipedia's).
4. `"titles"` archives get a title suggestion (top 3 each). One whose title holds every word of
   the query takes a slot at position 3 (or last, if fewer hits); others only fill empty slots.
5. The first `limit`, each `excerpt` cleaned (tags, entities, whitespace) and cut at a word to
   `excerpt` characters with "…". An empty Xapian snippet is replaced by the article's opening.
- `searched`: archives searched (full + titles). `results` may be empty (`[]`), never an error.
- `score`: 0–100 for full-text hits, 0 for title hits (for logs; models need not see it).

**read**: `id` is `<source id>/<entry path>` as `search` gave it; `length` 100–100000 Unicode
characters (default 8000; `max` is accepted as an alias). Resolution: the exact path, then with
spaces as underscores, then as a title, then libzim's best title suggestion, so a model's
slightly wrong id still lands; redirects are followed; `id` in the answer is the resolved one.
- `text`: the article as clean text (HTML to text; scripts, styles, tables, reference lists,
  figures, footnote marks and site navigation dropped, Stack Overflow's included). Headings are
  their own lines (`## Treatment` for h2, `### …` below), list items start with "- ".
- No `section`: the whole article from the top (its opening first), cut to `length`.
- `section`: matched to the h2 headings case-insensitively, then by containment either way
  ("Treatment Rewarming" → "Treatment"), then by shared words. Found: that section's text,
  `"section": <the heading>`, `"section_found": true`. **Not found is not an error**: the article
  from the top, as without a section, with `"section_found": false` (the bridge words it for the
  model: "No section “X”; here is the opening." plus `sections`). `section`/`section_found` are
  absent when no section was asked.
- `sections`: every h2 heading, in order (may be `[]`).
- `total`: the length in Unicode characters of what was cut (the article, or the section),
  **only when** `text` was cut; `text` never ends mid-word, so it may be a little shorter than
  `length`.

**Errors** (JSON-RPC `error`): `{"code": <int>, "message": "<a sentence for the model or the
log>", "data": {"reason": "<word>"}}`.

| code | reason | when |
|---|---|---|
| -32602 | `bad_params` | a missing or wrong parameter (no query, an id with no `/`) |
| -32601 | `no_method` | unknown method |
| -32001 | `folder_missing` | `open`: the folder isn't there or isn't a folder |
| -32002 | `no_access` | `open`: listing the folder was refused (EPERM/EACCES: TCC) |
| -32003 | `not_open` | `search`/`read`/`sources` before a successful `open` |
| -32004 | `not_found` | `read`: no such source id, or no such article in it (message names which) |
| -32005 | `not_text` | `read`: the entry isn't HTML or text (a PDF, an image; known from its MIME type, without reading it), or is text over 20 MB |
| -32010 | `internal` | anything libzim or Xapian threw (message has its text); the helper carries on |

An empty folder is not an error: `sources: []` (the bridge's `empty`). A ZIM that can't be
opened is a source with `"search": "none"` and `error` (`"no_access"` text when EPERM).

## Measured against a 13-file, 477 GB library (M5 Ultra, internal SSD, warm cache)

- `lantern-zim`: 13 MB stripped (libzim 9.8.2, Xapian 1.4.33, ICU 73.2 filtered data, zstd, xz;
  all static); links only libc++, libz, libSystem. Launch to `initialize` answered: 7 ms.
- `open`: 33 ms for all 13 archives; a recheck (`open` again, nothing changed): 0.2 ms.
- `search`: 4–110 ms (the slowest, "javascript array map", matches 200 K Stack Overflow pages);
  searches run one at a time (libzim's query parsing isn't thread-safe: two at once corrupted the
  heap), reads in parallel. 36 requests at once: all answered in 1.5 s, out of order.
- `read`: ~1 ms. Exit after stdin closes: 2 ms.
- Memory: 10 MB after `open`, 28 MB after one search, ~75–100 MB after many (RSS 125 MB after
  1,200 mixed requests: libzim's caches, then flat).
- Quality: the right article first for frostbite treatment, tourniquet, water purification,
  javascript array map, swift actor reentrancy, moby dick, canine parvovirus; second for
  hypothermia first aid (`Packages/ZimKit/smoke.py`, PASS).
