# CLI and MCP reference

[Documentation](README.md) / CLI and MCP

The CLI supports explicit read and write commands. MCP exposes five read-only tools
over stdio. Both use `BookshelfCore` and the same local database.

## Choose a binary and library

From a source checkout after building:

```sh
BOOKSIDE_CLI="$PWD/dist/Bookside.app/Contents/MacOS/bookside-cli"
"$BOOKSIDE_CLI" --help
"$BOOKSIDE_CLI" doctor
```

For the installed app, use
`BOOKSIDE_CLI="$HOME/Applications/Bookside.app/Contents/MacOS/bookside-cli"`.
This shell variable is just for these examples. `BOOKSIDE_DATA_DIR` selects the
database; the default is `~/Library/Application Support/Bookside`, or the pre-rename
`Bookshelf` folder there when only that one holds a library. `doctor` reports
that path, the discovered OCR executable, book count, and version.

Commands print JSON to stdout except `help`/`--help` and `version`/`--version`
(plain text), and `export` (Markdown). For structured version information, use
`doctor` fields `version` and `build_number`. `mcp` reserves stdout for protocol messages. Errors and OCR progress go to stderr; command failures
exit with status 1. Quote paths, multiword queries, and note text.

## Commands

`<book-id>` is the stable `id` returned by `books` or `import`. All page arguments
are **1-based PDF page indices**, which may differ from printed page numbers.

| Command | Effect |
| --- | --- |
| `help` or `--help` | Print usage; no database is opened. |
| `--version` or `version` | Print product version/build without opening a database. |
| `doctor` | Report library diagnostics, product version/build, and bundle identifier. |
| `import <PDF-or-folder>` | Register PDFs and original/OCR pairs; update the index. |
| `relocate <old-folder> <new-folder> [--apply]` | Report which books can follow a moved library folder; `--apply` rewrites their stored paths. See [relocation](#relocate-a-moved-library). |
| `books [title]` | List books, optionally filtered by title/category. |
| `inspect <book-id>` | Count PDF/text pages and **persist** inspection metadata. |
| `read <book-id> <PDF-page>` | Read page text with title, page, ID, and deep link. |
| `search <book-id> <text> [--exact-spacing]` | Return keyword matches on up to 20 pages. |
| `notes <book-id>` | Read notebook, highlights/comments, and bookmarks. |
| `note-set <book-id> <text>` | **Replace the entire notebook**, using its current revision. |
| `bookmark <book-id> <PDF-page>` | Toggle a bookmark; running twice removes it again. |
| `position <book-id> <PDF-page>` | Save the reading page and update recency. |
| `export <book-id>` | Print notebook and quotations/comments as Markdown. |
| `ocr <book-id> [options]` | Create a separate OCR copy; options below. |
| `ocr-accept <result-json>` | Attach a reviewed, unchanged candidate to the existing book. |
| `ocr-original <book-id>` | Select the original again, preserving notes and OCR copies. |
| `structure <book-id> --pages <first>-<last> [--resume]` | Recognize tables and formulas on those pages as review candidates for the current PDF file; see [structure layer](04-ocr.md#tables-and-formulas-structure-layer). |
| `structure-accept <book-id> --pages <first>-<last>` | Accept the reviewed candidates in that range; only accepted pages reach Pi. |
| `structure-status <book-id> [--pages <first>-<last>]` | Report states, other file versions and the discovered engine; `--pages` adds Markdown and blocks for review. |
| `mcp` | Run the stdio MCP server until the client disconnects. |
| `reading-mcp <book-id> <book\|page\|range> <first-page> <last-page> [provided-page provided-characters]` | App-owned read-only session limited to one book and an immutable PDF page range; no global registration is needed. |

### Read and export

```sh
"$BOOKSIDE_CLI" books "sample"
BOOK_ID="paste-the-id-returned-by-books"
"$BOOKSIDE_CLI" read "$BOOK_ID" 1
"$BOOKSIDE_CLI" search "$BOOK_ID" "독서 메모"
"$BOOKSIDE_CLI" search "$BOOK_ID" "독서 메모" --exact-spacing
"$BOOKSIDE_CLI" notes "$BOOK_ID"
"$BOOKSIDE_CLI" export "$BOOK_ID" > notes.md
```

Shell redirection writes `notes.md`; choose a new destination to keep an earlier
export. Exported notes are not a complete database backup.

### Relocate a moved library

Use `relocate` after a library folder moved, or was copied to another disk or sync provider.
Run it **before** importing the new folder: an import creates new books there, and notes stay
on the old ones.

1. Move or copy the folder, keeping the layout below it, and wait until the sync client lists
   every file. Cloud-only files can stay cloud-only.
2. Quit Bookside, stop OCR and other commands that write the library, and
   [back up the data directory](07-data-and-privacy.md#backup-and-restore). The change is one
   database transaction, but a running app keeps showing the old paths and an OCR run that is
   still in progress records them again.
3. Run the dry run and read `counts`, `unchanged` and `pendingOCRReviews`.
4. Run it again with `--apply`, keep its output, then open a few books.

```sh
"$BOOKSIDE_CLI" relocate "/path/to/old library" "/path/to/new library"
"$BOOKSIDE_CLI" relocate "/path/to/old library" "/path/to/new library" --apply
```

The old folder need not exist any more. Give it as the paths in `books` output spell it,
including letter case. The new folder must exist, and neither folder may contain the other.
Only presence and size are checked; no PDF is opened or downloaded.

| Field | Meaning |
| --- | --- |
| `applied` | `false` for a dry run, which changes nothing. |
| `oldRoot`, `newRoot` | The folders in the form used for matching. |
| `counts` | `matched` and `unchanged` books. Among the files of matched books, `sizeNotCompared` were found without a size check because the old file is gone, and `notFound` are in neither place. |
| `matched` | Each book's `bookID`, `title` and `files` (`from`, `to`, `found`, `sizeCompared`). With `--apply` these books were rewritten. |
| `unchanged` | Books left exactly as they were: `bookID`, `title`, `reason`, the blocking `path` and, for a conflict, `conflictBookID`. |
| `pendingOCRReviews` | OCR results of matched books that wait for review. See [pending reviews](#pending-ocr-reviews). |

| `reason` | Meaning and next step |
| --- | --- |
| `missing` | No regular file at `path`, which the book opens or which still exists at the old place. Copy the file there and run again. A file that was already gone before the move gets the same reason when the book opens it. |
| `size_mismatch` | The file at `path` differs in size from the old one, or is empty while the old one is gone. Finish or repeat the copy and run again. |
| `conflict` | Another book already records that path or file, usually because the new folder was imported first. There is no merge or delete command: restore a backup made before that import, then relocate. |
| `root_above_old_root` | The book was imported from `path`, above the old folder. Run `relocate` with `path` as the old folder and its counterpart as the new one. |

To match, the file a book opens must be at the new path, and no file it records may be left
behind at the old place. `found: false` marks a record, such as the original behind a
selected OCR copy, whose file is in neither place. Check these before applying if the old
folder was moved rather than copied.

Unchanged books do not make the command fail; invalid folders and database errors exit with
status 1. When no stored path is under the old folder, as on a second run after everything
moved, the counts are zero and a note goes to stderr. Resolve `unchanged` before importing the
new folder, because an import adds their files there as new books. Relocation is described in
[architecture](05-architecture.md#relocating-a-library-root).

#### Pending OCR reviews

A saved OCR report names its PDFs by path. When one of those paths moves, `--apply` writes a
copy of the report with the new paths to `Logs/` in the data directory. The copy keeps every
other field, and the saved file is not modified. The app's review button then uses the copy.
With the CLI, pass the entry's `report` from the `--apply` output to `ocr-accept`; a result
file saved from `ocr` still names the old paths. A later `relocate` run does not list the
review again.

```sh
"$BOOKSIDE_CLI" ocr-accept "/path/to/data directory/Logs/ocr-<id>-result.json"
```

Each candidate has one entry, and the app reviews the last one listed for a book.

| Field | Meaning |
| --- | --- |
| `bookID`, `path` | The book and its candidate PDF as recorded after the move. |
| `report` | The saved report in a dry run; the report recorded for the review after `--apply`. |
| `rewrite` | `true` when a path in the report moves, so `--apply` writes the copy. |
| `blocked` | Present when accepting would still fail, or when the report was not examined. |

| `blocked` | Meaning and next step |
| --- | --- |
| `report_outside_logs` | The report is outside `Logs/`, so it is neither read nor rewritten. If it names old paths, run OCR again. |
| `report_invalid` | The report is missing, is not an OCR report or describes another candidate. Run OCR again. |
| `source_changed` | The report was made from a PDF the book does not open now, for example before another OCR copy was accepted. Run OCR again. |
| `copy_missing` | No regular file at `path`. Copy the candidate PDF there, then accept the listed `report`. |

`ocr-accept` reads both PDFs to compare their hashes with the report, so download cloud-only
files before accepting.

### OCR options

| Option | Default / behavior |
| --- | --- |
| `--language <code>` | `kor`; accepted: `kor`, `eng`, `jpn`, `chi_sim`, `chi_tra`, `und`. |
| `--output <new.pdf>` | Next available `_ocr.pdf` filename beside the source; existing files are refused. |
| `--redo` | Replace invisible OCR in a prepared copy; otherwise use missing-text mode. |
| `--review-only` | Create candidate and report without attaching it. |

Default CLI OCR may attach a result that passes quality checks. A result needing
review is retained but not automatically attached. For controlled review, use the
[review-only workflow](04-ocr.md#cli-review-workflow).

### Structure layer output

`structure` prints `counts` (`processed`, `candidate`, `needsReview`, `failed`,
`skipped`, `keptAccepted`), the page lists behind them, `needsReview` with each
page's reasons, the engine and model versions, `logPath`, `serverLogPath` and
`fileSHA256`. Progress goes to stderr; Ctrl-C stops the run and keeps finished
pages for `--resume`. `structure-accept` prints `accepted`, `alreadyAccepted`,
`needsReview` (never accepted) and `missing`. All three commands use the active PDF
file of the book, so results of another file version are not changed or shown.

## Register MCP

After installing the app in `~/Applications/Bookside.app` or `/Applications/Bookside.app`:

```sh
./scripts/register-mcp.command
```

The helper calls each available client's official registration command and keeps
existing `bookside` entries unchanged. Once the `bookside` entry exists, it removes a
pre-rename `bookshelf` entry only when that entry runs `bookshelf-cli`. If both installation locations exist, set
`BOOKSIDE_APP_PATH` to the desired absolute app path. Missing apps or supported
clients produce an error. Its final message alone does not prove a
client was installed, a registration was added, or a connection succeeded.

Verify in the clients you use:

```sh
codex mcp get bookside
claude mcp get bookside
```

Restart those clients, confirm the five tools are available, and request
`list_books` before relying on page/notes access. Registration, discovery, and a
successful call are separate checks. The repository's protocol test does not test
your client configuration or make a model request.

For another MCP client, configure a **stdio** server with the absolute installed
binary path as `command`, `["mcp"]` as `args`, and an optional absolute
`BOOKSIDE_DATA_DIR` in its environment. JSON configs generally do not expand `~`,
`$HOME`, or shell variables. Use your actual full path and the client's schema.

### DMG-only installation

The registration helper lives in the source checkout. If you installed only the
DMG, configure a stdio server directly in your client with
`/Applications/Bookside.app/Contents/MacOS/bookside-cli` and the argument `mcp`.
For a new registration with the corresponding client installed:

```sh
codex mcp add bookside -- /Applications/Bookside.app/Contents/MacOS/bookside-cli mcp
claude mcp add --scope user --transport stdio bookside -- /Applications/Bookside.app/Contents/MacOS/bookside-cli mcp
```

Use only the command for your client and adjust the path if you installed elsewhere.
Inspect an existing `bookside` registration first rather than replacing it blindly.
Restart the client and verify an actual tool call as described above.

## MCP tools

The official Swift MCP SDK is pinned in `Package.swift`. Schemas live in
[`MCPServer.swift`](../Sources/BookshelfCLI/MCPServer.swift).

| Tool | Arguments | Response and bounds |
| --- | --- | --- |
| `list_books` | Optional `query`, `limit` | `total` and summaries; limit defaults to 25, clamped to 1-100. Availability is reported without bulk downloads. |
| `read_page` | Required `book_id`, `page` | Title, page, text, URL; capped at 24,000 Swift characters with `truncated`. |
| `search_book` | Required `book_id`, `query`; optional boolean `ignore_whitespace` | Up to 20 page excerpts/URLs; default `true`, response echoes the mode. |
| `get_notes` | Required `book_id`; optional `offset` | Notebook chunks of 12,000 Swift characters, `next_offset`, total characters, first 50 highlights, total highlights, bookmarks. |
| `get_reading_context` | None | Most recently saved reading context, or `book: null`; may describe a closed session, not a live selection. |

Follow `next_offset` for the remaining notebook. MCP highlights currently have no
pagination beyond the first 50. CLI `notes` returns the full highlight collection.

Results use MCP text content containing JSON. Tool execution failures set
`isError: true` with a message. Transport success alone is not tool-call success.

Example tool arguments:

```json
{"name":"search_book","arguments":{"book_id":"your-book-id","query":"독서 메모","ignore_whitespace":true}}
```

Search is keyword search. Normalization does not correct characters, rewrite quotes,
or add semantic retrieval. See [search behavior](02-reading-and-notes.md#searching-ocr-text).

### In-app book reading tools

The learning chat starts `reading-mcp` with the app's selected book/range.
This is separate from the five-tool external library server. It exposes only:

| Tool | Behavior |
| --- | --- |
| `get_book_overview` | PDF page count, permitted range and embedded outline with chapter boundaries. |
| `search_book` | Whitespace-tolerant keyword search within the range; up to 12 original excerpts and a continuation page. |
| `read_pages` | Up to 10 pages / 24,000 characters per call, with `nextPage` and `nextOffset` for complete retrieval. Each page has `source`: `structure` for an accepted structure page (Markdown with tables and LaTeX, in place of the text layer) or `text_layer`. |
| `get_reading_coverage` | Fully read pages, excerpt source pages and pages without extractable text for this request. |

These tool schemas have no `book_id` or file-path argument. The server rejects out-of-range
pages and extra arguments. Both servers use a narrow initialization adapter for Swift MCP
SDK 0.12.1: object-valued experimental client extensions (such as Codex `codex/auth-change`)
are ignored because this local server does not implement them. Standard capabilities and
all non-initialization messages are preserved.

## Deep links and the trust boundary

Page results include `bookside://book/<book-id>?page=<number>`. The app must be
registered with macOS and use the same library for the ID to resolve.

MCP cannot import, change notes, start OCR or structure recognition, accept results, or delete files. What “read-only” does not
guarantee, how to treat document text, and what a client can send to its model provider
are described in [privacy](07-data-and-privacy.md#mcp-and-external-models).
