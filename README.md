# gdocs-mode

Bidirectional sync between local Org mode buffers and remote Google Docs
documents.

A Google Doc opens as a local `.org` buffer; edits made locally can be pushed
back, and remote changes are detected and pulled automatically. The goal is to
give Org users the same editing experience for Google Docs that they already
have for local files.

**Note:** this is still work in progress and some rich content does not
properly sync.

## Features

- **Pull** — fetches the current remote content and rewrites the local buffer.  
Headings, paragraphs, bold/italic/code spans, bullet and numbered lists,  
tables, code blocks, and inline image metadata convert to Org equivalents.  
Remote images are represented by explicit remote-object placeholders: standalone  
images use `#+gdocs_inline_object:` and images embedded in prose use  
`@@gdocs-inline-object:image ENTITY WIDTHxHEIGHT content-id=CONTENT@@`; the  
image bytes are not downloaded. The placeholder of an image that is a link ends  
with `link=URL`, see [Usage](#usage).  
Date, person, file, dropdown and placeholder smart chips are decoded the same way and rendered as Org chip  
links whose hidden target carries the remote identity, for example  
`[[gdocs-chip:date:ENTITY][2026-09-24 Thu]]`; the description shows the  
payload (an Org-style date, the contact name, the file's title, the dropdown's option or the placeholder's label) with the `org-date` face on  
date chips. A file chip's target also holds the file's URL, and opening the link opens the file. The semantic value behind the link is what push matching compares, so  
a reformatted description that parses to the same calendar date still matches. Rendered  
tables pad their cells so every row shares the same display widths, and emphasis markers  
are placed so Org actually parses the result (boundary whitespace moves  
outside the markers and links). Pull parses its own Org text back. A paragraph  
whose text does not read back exactly is rendered again without emphasis. If  
it still does not read back, for example plain text that starts with `- `, its  
markup characters are protected by invisible characters (U+2060 before, U+200C  
after) that push removes. In a link description, brackets, underscores and  
backslashes are surrounded by U+2060 (word joiner) for the same reason. Org does  
not count U+2060 as whitespace, so emphasis around such a description still  
parses. A real U+2060 or U+200C in a description is doubled. Older pulls used  
U+200B, which push still removes.  
Comments are pulled into a local `* Comments` subtree, see [Comments](#comments).  
A thread with an unambiguous anchor gets a reserved `[fn:gdocs-comment-N]`  
reference in the text. Only these references and the generated subtree are  
stripped before a body push; ordinary numeric and named Org footnotes remain  
content. Pull fails visibly if the remote body already uses the reserved namespace.
- **Push** — writes the changes of the local Org buffer to the remote document in place: only the changed characters are deleted, inserted or restyled, see [Usage](#usage). In a single-tab document, a change that the in-place plan cannot express falls back to `gdocs-push-backend`, see [Push backends](#push-backends).
- **Auto-sync** — a periodic timer (`run-with-timer`) polls the remote revision
every `gdocs-auto-sync-interval` seconds. Its decision table is:

| Remote/local revision state | Local body | Action |
|-----------------------------|------------|--------|
| Different                   | Clean      | Pull     |
| Same                        | Dirty      | Push     |
| Different                   | Dirty      | Warn once for that remote revision; take no action |
| Same                        | Clean      | Take no action |
| Either revision unavailable, or state fetch fails | Either | Report a diagnostic; take no action |

Local dirty state is determined from a hash baseline refreshed after successful
syncs, not from `buffer-modified-p`. The baseline is persisted in
`GDOC_CONTENT_HASH` and restored when the mode is enabled; a missing or malformed
baseline is `unknown`, so auto-sync reports it and does not even start a remote
probe. At most one edit-state probe is in flight per buffer, and disabling or
re-enabling the mode invalidates callbacks from an earlier lifecycle. A pull also
captures the body hash and `GDOC_REVISION` at dispatch and refuses to overwrite the
buffer if either changes before the asynchronous response is applied. A manual
`gdocs-push-remotely` applies the conflict and verified-no-op rules described
below.

- **Org link interception** — opening a `docs.google.com/document/d/...` link
in Org opens it through `gdocs-mode` instead of the browser.

### Push backends

A push edits the document in place, see [Usage](#usage). The backends below apply only when the in-place plan of a single-tab document is refused; the push then logs the reason. When the backend fails too, the warning gives both reasons, the in-place one first. `gdocs-push-backend` defaults to `ot-encode`:

| Backend | Behavior |
|---------|----------|
| `ot-encode` | Default. Rebuilds the document model from the local Org buffer, deletes the existing OT body, and inserts a complete re-encoding with supported styles and structure. |
| `ot-incremental` | Decodes the live OT body into a document model and computes a paragraph-level model diff. Safe changed regions use incremental operations. If the changed region contains a list, table, standalone inline object, or inline object embedded in prose, it falls back to the same full replacement/re-encoding as `ot-encode`; unchanged image paragraphs outside the changed region can remain incremental. |
| `plain` | Legacy/experimental incremental plain-text diff. Emits only `is`/`ds` text operations and no style information; it is lossy and not recommended. |

`ot-encode` sends the full delete/insert/style command list in one save.
`ot-incremental` uses a paragraph-model diff when the changed region is safe;
list, table, standalone inline-object, and inline-object-in-prose changes fall
back to the `ot-encode` full replacement. Legacy `plain` can apply pure prepend
and append operations, mappable single-region replacements, and disjoint
paragraph changes. Replacements use sequential single-operation saves, and
multi-region edits are rebuilt latest-first against freshly verified state.
Plain pushes carry no style operations and can therefore lose formatting.

### Push safety and completion

Every plan is preflighted against capability data decoded again from the
freshly fetched remote OT state; persisted or buffer-local summaries are not
trusted. A full replacement is refused when it would discard a destructive
unsupported capability. An incremental edit is allowed only when every
unsupported capability permits untouched preservation, has a known range, and
no deletion or insertion boundary touches that range. Invalid or changed inline
object markers, ambiguous remote objects, and any plan for which preservation
cannot be proved are refused before `/save`. A no-op still validates local and
remote inline-object representations, but untouched unsupported ranges need no
write-preservation proof.

For a changed body, the fetched remote revision must equal the buffer's
`GDOC_REVISION`; a mismatch is a revision conflict and no write is attempted.
There is one intentional exception: when the canonical local body already
matches the freshly fetched remote body, capability preflight still runs but
the command sends no `/save`. That verified no-op records the fresh remote
revision as the new baseline, even when the old `GDOC_REVISION` was stale.

Push is asynchronous. A package-wide synchronization lock covers the initial
fetch and the complete save/verification chain; overlapping synchronization is
skipped, and the lock is released on success or error. Asynchronous failures are
reported through the warning log. A successful save or verified no-op updates
`GDOC_REVISION`, `GDOC_CONTENT_HASH`, and `GDOC_SYNCED_AT`, then marks the
buffer synchronized. If a multi-stage plain push commits an intermediate
operation and a later stage fails, only its revision may be recorded; no final
content-hash baseline is written.

A transport error, server rejection, or malformed success response after
dispatch has an ambiguous outcome. The mode refetches the document and compares
both body and revision with the expected pre- and post-operation snapshots. An
observed committed result is accepted. A throttle rejection may be retried once
only when the exact pre-operation state is still present, and the operation is
rebuilt against that fresh state rather than replayed. Conflicting, undecodable,
or otherwise indeterminate outcomes fail closed without a final hash baseline.

### Spacing canonicalization

Pull/render uses a structural spacing policy rather than rewriting the final
text with a regular expression:

- every Google Docs empty paragraph is one Org blank line, including empty paragraphs at the start and end of the document or tab, except an empty last paragraph, the one the tab's final newline ends, which is not shown; a blank line added at the end of a tab adds an empty paragraph before that one;
- between two entries one of which is a heading, `#+title:`, or `#+subtitle:`, one more blank line is padding: a heading directly after a paragraph has one blank line before it, and a heading after one empty paragraph has two;
- one blank line before the next tab heading and before the generated `* Comments` heading is padding too;
- empty paragraphs between source-code paragraphs remain empty source lines, and heading padding is never inserted inside a source block;
- lists stay contiguous unless a blank line separates them.

Add or remove empty paragraphs by adding or removing blank lines. Push parses blank lines with the same rule, so padding never becomes a new remote paragraph.

### Comments

Each comment thread is a `**` entry under `* Comments`, titled with its author and first line. The thread's text is the footnote definition that its reference in the text points to. Each reply is a `***` entry titled with its author and time; a reply that resolved or reopened its thread says so in its title. Every entry has its Google id in `GDOC_COMMENT`.

```org
** DONE Ann Example: Are these all scheduled?
:PROPERTIES:
:GDOC_COMMENT: doco.example
:GDOC_RESOLVED: t
:END:
[fn:gdocs-comment-4] Are these all scheduled?

*** Bob Example [2026-11-16 Mon 10:43]
:PROPERTIES:
:GDOC_COMMENT: doco.reply
:END:
Yes, all scheduled.
```

A resolved thread is `DONE`. To reply, add a `***` entry without an id under the thread: its body is the reply, or its title when the body is empty. To resolve a thread, mark it `DONE`; to reopen it, remove `DONE`. `:LOGGING: nil` on `* Comments` keeps Org from logging these state changes. Replies and state changes make the buffer dirty, so auto-sync sends them.

A push sends comment changes before the body. Each change resends its thread, as Google returned it, with one new record, as the Docs editor does. The change is confirmed when the response shows the new record and the thread's state. The reply's entry then gets its id, and the thread its new `GDOC_RESOLVED`. A reply to a resolved thread reopens it, as in the Docs editor; a thread that stays `DONE` is then resolved again. Replies are posted as you. A new `**` entry without an id is not sent, since a new thread needs an anchor in the text; the push logs a warning.

Each comment post raises the document revision without changing its text. After the posts, the document is fetched again; if its Org view did not change, the buffer takes the new revision, so a body edit in the same push is not refused.

### Supported content

The supported round-trip surface is headings, paragraphs, inline emphasis, links, lists, tables, and source blocks. Google Docs inline images are pulled as placeholders. A push can delete, copy and upload images, see [Usage](#usage). A standalone pulled image is rendered as an explicit remote placeholder such as:

```org
#+gdocs_inline_object: image kix.example 468x102 content-id=s-blob-v1-IMAGE-example
```

The placeholder is metadata, not prose and not an Org image link. Its entity ID, object kind, content ID, and dimensions form its stable identity. An image that is a link has `link=URL` at the end of its placeholder; the link is not part of the identity, so it can change in place, see [Usage](#usage). Do not edit, remove, move, or recreate it and then push: a full-replacement push is refused rather than silently deleting the remote image. A safe incremental edit may proceed only when the remote image is matched to its unchanged local placeholder and the edit range is proven not to touch it. A push can delete, copy and upload images, see [Usage](#usage); a fallback full replacement in a single-tab document refuses any image change.

Smart chips follow the same policy with `date`/`person`/`file`/`dropdown`/`placeholder` object  
kinds. They render as Org chip links such as  
`[[gdocs-chip:date:kix.example][2026-09-24 Thu]]`,  
`[[gdocs-chip:person:kix.example][Jane Doe]]`,  
`[[gdocs-chip:file:kix.example:https://docs.google.com/document/d/ID/edit][Plan]]`,  
`[[gdocs-chip:dropdown:kix.example][In Progress]]` and  
`[[gdocs-chip:placeholder:kix.example][Person]]`; Org hides the target and shows  
only the description. The chip's semantic value (calendar date, contact name, file URL and title, dropdown option, or placeholder label)  
is the editable-identity field: an unchanged chip is preserved by incremental  
edits that do not touch it. A push can create, change and delete chips, see  
[Usage](#usage); a fallback full replacement in a single-tab document refuses  
any chip change.

## Requirements

- Emacs **29.1+**.
- [`request`](https://github.com/tkf/emacs-request) **0.3.2+**.
- `curl` available on `PATH` at runtime. Pull, push, auto-sync, and comments
networking invoke external `curl` subprocesses.

The core package does not use SQLite. Emacs built with SQLite support is required
only for the optional Firefox-cookie example below, which calls `sqlite-open` and
`sqlite-select`. Other `gdocs-auth-function` implementations do not inherit that
requirement.

## Installation

Clone the repository and point `use-package` at it:

```elisp
(use-package gdocs-mode
  :load-path "~/path/to/gdocs-mode/"
  :config
  (setq gdocs-auth-function #'my/gdocs/firefox-cookies)) ; see Authentication
```

If you use [`elpaca`](https://github.com/progfolio/elpaca) or
[`straight.el`](https://github.com/radian-software/straight.el), install
directly from Git:

```elisp
;; elpaca
(use-package gdocs-mode
:ensure (:host github :repo "vleonbonnet/gdocs-mode"))

;; straight
(use-package gdocs-mode
  :straight (gdocs-mode :host github :repo "vleonbonnet/gdocs-mode"))
  ```

## Authentication

The mode never talks to Google directly about credentials. Instead,
`gdocs-auth-function` holds a function of no arguments that returns an alist of
HTTP headers to attach to every request. It is called fresh on every request,
so backends may compute timestamp-sensitive headers inside it. Two header
shapes are recognised:

| Backend                  | Returned alist                              |
|--------------------------|---------------------------------------------|
| Cookie (browser session) | `(("Cookie" . "SID=…; HSID=…; SSID=…; …"))` |
| OAuth2                   | `(("Authorization" . "Bearer ya29…"))`      |

The cookie backend works for both read and write. OAuth bearer tokens currently
work only against the read-side REST API — the `/save` (push) endpoint still
requires cookie auth that matches a real browser request. Wiring the documented
OAuth `documents.batchUpdate` endpoint to remove the cookie dependency on push
is the main piece of remaining work.

### Bootstrap backend: Firefox cookies

The quickest way to exercise the mode end-to-end is to derive a session from a
logged-in Firefox profile. This reads `cookies.sqlite` directly via Emacs's
built-in `sqlite-open`. It is a **development-tier mechanism** — no secrets
manager, no rotation, no logout detection — and should not be used in shared or
multi-user setups.

```elisp
(defun my/gdocs/firefox-cookies ()
  "Return google.com cookies from Firefox as a Cookie header alist."
  (let ((src (expand-file-name
              ;; Adjust the profile path to your platform / profile id:
              ;;   macOS:   ~/Library/Application Support/Firefox/Profiles/<id>.default-release/
              ;;   Linux:   ~/.mozilla/firefox/<id>.default-release/
              ;;   Windows: %APPDATA%/Mozilla/Firefox/Profiles/<id>.default-release/
              "~/Library/Application Support/Firefox/Profiles/XXXXXXXX.default-release/cookies.sqlite"))
        ;; Firefox holds an exclusive lock on the live DB, so work off a copy.
        (tmp (make-temp-file "gdocs-cookies" nil ".sqlite"))
        db rows cookies)
    (unwind-protect
        (progn
          (copy-file src tmp t)
          (setq db (sqlite-open tmp))
          ;; Order DESC so the preferred host's row is visited last and wins.
          (setq rows (sqlite-select
                      db
                      (concat "SELECT name, value, host FROM moz_cookies "
                              "WHERE host LIKE '%google.com' "
                              "ORDER BY CASE "
                              "  WHEN host = 'docs.google.com' OR host = '.docs.google.com' THEN 1 "
                              "  WHEN host = '.google.com' THEN 2 ELSE 3 END DESC")))
          (sqlite-close db)
          (setq db nil)
          (dolist (row rows)
            (setf (alist-get (car row) cookies nil nil #'equal) (cadr row)))
          (list (cons "Cookie"
                      (mapconcat (lambda (c) (format "%s=%s" (car c) (cdr c)))
                                 cookies "; "))))
      (when db (ignore-errors (sqlite-close db)))
      (ignore-errors (delete-file tmp)))))
```

When the same cookie name appears for multiple hosts, `docs.google.com` wins
over `.google.com`, mirroring the host priority the browser uses so that
`SAPISID`/`SID` resolution matches what Firefox sends.

For anything beyond local experimentation, write your own
`gdocs-auth-function` that obtains browser-session cookies from an appropriate
credential store such as a password manager or the macOS Keychain. An OAuth
refresh-token flow is suitable only for pull/read requests until push is moved to
a documented OAuth-capable API.

## Usage

| Command               | What it does                                                   |
|-----------------------|----------------------------------------------------------------|
| `gdocs-open`          | Open a Google Docs URL or document ID (or the link at point).  |
| `gdocs-create`        | Create a Google Doc with a title and open it.                  |
| `gdocs-rename`        | Rename the current buffer's Google Doc.                        |
| `gdocs-pull-locally`  | Fetch remote content and rewrite the local buffer.             |
| `gdocs-push-remotely` | Push local Org changes back to the remote document.            |
| `gdocs-out-of-date`   | Check whether the remote document has advanced.                |
| `gdocs-mode`          | The Org minor mode that ties pull/push/auto-sync together.     |
| `gdocs-publish-file`  | Publish a source Org file as the body of a Google Doc (one-way projection). |
| `gdocs-publish-preview` | Show the conversion preview, disclosed fallbacks, and blocking content for a source file. |
| `gdocs-publish-check` | Compare a source file with its published document (read-only drift check). |
| `gdocs-session-reset` | Delete the persisted `/save` SID/request-id session and create a new one on the next push. |
| `gdocs-recon-dump` | Write read-only OT reconstruction and summary dumps to unpredictable mode-0600 temporary files. |
| `gdocs-debug-comments-fetch` | Fetch comments into `*gdocs-comments-debug*` for diagnostics; does not push. |
| `gdocs-debug-push-state` | Write a read-only push-planning dump to an unpredictable mode-0600 temporary file. |

When called from Lisp with a callback, `gdocs-pull-locally` completes it
exactly once as `(CALLBACK BODY ERR)`. If another sync operation owns the
global lock, it returns a nil body and `"sync busy"` without disturbing that
operation. Interactive busy pulls continue to log a warning.

Diagnostic dumps and the comments debug buffer contain sensitive document,
comment, and raw OT content. They persist until explicitly deleted or killed.
The commands report exact generated paths without logging raw content; supplied
output paths are honored. Delete file dumps after use, for example with
`M-: (delete-file "/exact/path/reported/by/the/command")`, and kill
`*gdocs-comments-debug*` when finished.

Open a document with `M-x gdocs-open` and paste the URL or document ID. The
mode opens (or reuses) a local `.org` buffer named after the document title and
performs an initial pull. `gdocs-mode` auto-enables in any Org buffer that
carries a `GDOC_ID` property, and the mode line shows an indicator while it is
active.

For a document with multiple tabs, pull puts every tab in the same Org buffer. Each tab is a heading with a `GDOC_TAB` property; nested tabs become nested headings, and headings within a tab are shifted below its heading. The document name appears once as the file's `#+title:`; editing that line renames the document on the next push. A tab emoji appears both in its heading and in `GDOC_TAB_ICON`. The document's original tab may have an icon and may sit anywhere in the tab order. An empty tab pulls as an empty heading. Opening a URL with `?tab=…` moves to that tab after pull. Single-tab documents keep their existing unwrapped layout.

A push writes changes in place, in a single-tab document as in each tab of a multi-tab one; a single-tab document is handled as its one tab. A push to a multi-tab document saves one changed tab per push. Changes inside existing paragraphs, including headings, list items and table cells, are written in place: only the changed characters are deleted, inserted or restyled. Colors, fonts, comments, bookmarks, chips, and paragraph and list formatting stay on the text they belong to. Google gives inserted text the style of the character before it, so new text that should look different copies the full style of the nearest text with the same link and code formatting. Org may show a paragraph with less styling than it has, for example without an underline that Org cannot express; text inserted next to text that looks the same in Org takes that text's real style.

A restyle of a paragraph's whole text, such as striking a whole list item, also restyles its newline and its bullet, as the Google Docs editor does.

New text looks like text made in the Google Docs editor:

- A link that a push or a publication creates or changes is blue (#1155cc) and underlined. A link removed in Org loses that look. A link that already exists keeps its look, also when part of its text changes. Google Docs underlines every link, so Org shows no underline on a link: `[[url][_text_]]` is the same as `[[url][text]]`.
- A new paragraph takes its named style: a heading has the space above and below of its heading style. A new list item has the indent of its list level, so its wrapped lines line up with its text, after the bullet. Without that style, Google Docs gives a paragraph no spacing and a list item no hanging indent.

Push pairs each old paragraph with its new version before it computes edits. A paragraph that appears unchanged in the new text is kept, rather than rewritten into a similar new paragraph next to it.

Google Docs checklists show as Org checkboxes, `- [ ] item` and `- [X] item`. Changing a box checks or unchecks the item. A new item with a checkbox becomes a checklist item with that state. The partial state `[-]` has no Google equivalent and stays literal text.

A Google list shows as `-` items when Google shows it with bullets, including lists pasted from HTML, whose bullets are discs, circles or squares, and lists with no marker. It shows as `1.` items when Google numbers it. A push refuses to change an existing list item between bullets and numbers: change a list's type in Google Docs. A buffer pulled before gdocs-mode read pasted bullets shows them numbered, so pull it again before you push it.

Paragraphs of any kind can be added or removed whole, at any place in the tab, including after its last paragraph:

- A new paragraph is inserted at the start of the paragraph after it, which keeps that paragraph's formatting. It gets the default paragraph style, and a heading gets its level.
- A heading moved to another level, such as `** Topic` that becomes `* Topic`, keeps its text, its heading id and its Org-visible styles, and takes the look of its new level: explicit font size, color and font family on its text, and explicit space before, space after and line spacing on its paragraph, are reset to the document's heading style. Headings pasted from HTML carry such explicit styles. A link keeps its color and code its font. A new heading gets the same look, not that of the headings near it. A heading whose level does not change keeps its styles.
- A plain paragraph or heading without images or chips that moves elsewhere, deleted in one place and added in another, keeps its paragraph style, and its text styles when its Org text did not change. A plain paragraph whose text changed a little as it moved keeps its paragraph style.
- Org merges adjacent Google lists into one list, so a list item's Org level follows its indent: a list that Google indents like the second level of the list before it shows as nested under that list's item. A new list item copies the Google list, level and indent of the nearest item at its Org level, so it lines up with the items around it. An Org list that continues no Google list becomes a new Google list.
- Rows and columns of a table can be added and removed, as the Google Docs editor does it. A removed row or column is deleted with its cells, and the other cells, their styles, comments and column widths stay. A new row copies the row above it, or the first row when it comes first: its row height, header pinning, and cell padding, borders and background. A new column copies the nearest old column on its left, or on its right when it comes first, with its width. Cell text edits stay in place.
- The rows and columns of a table with merged cells cannot change, because Org shows a merged cell as separate cells. Its cell text can change. A table whose Org view does not read back exactly, such as a table inside a cell, can only be changed in Google Docs. The push names the table by the text of its first cell.
- Removing the last paragraphs of a tab leaves no empty paragraph at its end.
- A heading that a link in the document points to shows its Google heading id in a drawer, `:GDOC_HEADING: h.example`. A new heading with that drawer gets the id, so links to a heading that was deleted and written again keep working. Adding the drawer to an existing heading gives it the id. An id that another heading of the tab has is refused.

Chips and images can be added, changed and deleted:

- A date chip is written `[[gdocs-chip:date:new][2026-11-20 Fri]]`. Changing the date of a chip that shows a time keeps that time.
- A person chip needs an email. Write `[[gdocs-chip:person:jane@example.com][Jane Doe]]`, or use the name of a person chip already in the document.
- A file chip is written `[[gdocs-chip:file:URL][Title]]`. Its file type comes from a chip of the same file in the document, or from the URL for Google Docs, Sheets and Slides. Changing a file chip's title or URL replaces the chip.
- To choose another option of a dropdown chip, write the option's name as its description, without brackets: `[[gdocs-chip:dropdown:kix.example][Completed]]`. Case does not matter. The chip is updated in place, as Google Docs does it. A name that is not an option is refused, and the refusal lists the options. A new dropdown copies an existing dropdown's link, with any option of that dropdown.
- To fill a placeholder chip, replace its link with a person or date chip link. A new placeholder is written `[[gdocs-chip:placeholder:new][Person]]` or `[[gdocs-chip:placeholder:new][Date]]`.
- A new image can copy an image already in the document: copy its `#+gdocs_inline_object:` line.
- A deleted chip or image is deleted from the document, not only from the text.

To insert an image from a PNG or JPEG file, write an Org link to the file without a description, alone on its line:

```org
#+attr_gdocs: :width 300
[[file:charts/latency.png]]
```

- A relative path starts from the buffer's directory, `default-directory`.
- `#+attr_gdocs: :width N` on the line above the link is optional. It sets the width in points, and the height keeps the image's proportions. Without it, the image has its natural size, one pixel being 0.75 point, scaled down to the width between the page margins.
- To replace an image, put the link in place of its `#+gdocs_inline_object:` line. The push deletes the old image and inserts the new one at that place.
- The push uploads each linked file once, as the Docs editor does, then inserts the images in place. After the push, each link shows as the image's `#+gdocs_inline_object:` line.

Before anything is sent, the push refuses an image link that it cannot upload or that would reach the document as a link to a local file:

- a file that is missing, is not PNG or JPEG, or is larger than Google Docs takes: 50 MB, 25 megapixels, and fewer than 32767 pixels a side
- an image link that shares its line with text, or is in a list, table, heading or block
- `#+attr_gdocs` with anything but a positive `:width`, or above anything but an image link

To push a link to an image file instead, give the link a description: `[[file:chart.png][Chart]]`. Before any upload, the push plans its changes with stand-in images, so a push that is refused for another reason uploads nothing.

An image can be a link, as when you select an image in the Docs editor and add a link: a click on the image opens the address. Google Docs stores the link as it stores the link of text, on the character that holds the image's place in the text.

To insert an image that is a link, write the image file as the description of an Org link to the address, alone on its line. This is Org's syntax for an image that is a link.

```org
#+attr_gdocs: :width 300
[[https://example.com/dashboard][file:charts/latency.png]]
```

The push uploads the image as above and makes it a link to the address. `#+attr_gdocs: :width N` works as for an image without a link. The address must be an `http`, `https`, `mailto` or `ftp` link. After the push, and after a pull, the image shows as its placeholder with the address at its end:

```org
#+gdocs_inline_object: image kix.example 300x150 content-id=s-blob-v1-IMAGE-example link=https://example.com/dashboard
```

An image in prose shows the address the same way: `@@gdocs-inline-object:image ENTITY WIDTHxHEIGHT content-id=CONTENT link=URL@@`.

To add, change or remove the link of an image in the document, edit `link=URL` at the end of its placeholder: add it, change the URL, or delete it. The push changes the link in place, as the Docs editor does. It does not upload, delete or move the image.

The push refuses an image link that it cannot write safely:

- a link to a local file or to an address without a scheme, such as `[[file:report.pdf][file:chart.png]]`, `link=file:///tmp/a.png` or `link=charts/a.png`. A placeholder can link to an address with a scheme other than `file`, such as `https:`, `mailto:` or `tel:`, or to a place in the document, such as `#heading=h.example`.
- an address with a blank, a control character or `@@`, which a placeholder cannot show. Percent-encode it, such as `%20` for a space. A pull shows the image without `link=` when Google Docs holds such an address. The push then refuses to change that image's link or size, which would drop the address, but it can delete the image.
- an image placeholder inside the description of an Org link. Write `link=URL` at the end of the placeholder instead.
- a push that would remove the links of images from a buffer pulled before gdocs-mode showed image links. Such a buffer shows a linked image without `link=`. Pull the buffer and make your edits again, since the pull replaces them. A buffer that showed a link records `GDOC_IMAGE_LINKS`, see [Buffer metadata](#buffer-metadata).

After a push that adds chips or images, the buffer is pulled again so that it shows their new identifiers. Deleting all of the text a comment is anchored to is allowed, but Google keeps the comment without an anchor, and the push logs a warning.

The push refuses these changes before any `/save`:

- edits in more than one tab
- renaming, moving, adding or deleting tabs, or content outside the tab headings
- changing a paragraph whose Org view does not read back exactly as its Google text, which the refusal names

After each save the document is fetched again. The push is accepted only when exactly one revision was added and the other tabs are unchanged. The edited tab must also decode to the predicted text and Org-visible styles. It must anchor exactly the expected entities and comments: the old ones less those the push deleted, plus those it created. A save that commits but does not read back as planned is reported, and you should pull. A save that Google rate limited (HTTP 429) or rejected for its session token (HTTP 400), and that left the document untouched, is planned again from the fresh state and retried, up to five attempts. A save Google refused as invalid (HTTP 550) is not retried. `gdocs-publish-file` still refuses multi-tab documents.

### Source-file publication (one-way Org → Google Docs)

For documents whose source of truth is a plain Org file (not a synced buffer), `gdocs-publish-file` publishes it as the full body of a Google Doc. The source file is never modified; the Google Doc is a projection.

The command: converts the source and refuses blocking unsupported content; discloses lossy conversions before writing (quotes, source-block languages, footnotes-as-text, …) and confirms them interactively; refuses to overwrite a document whose non-empty body was never published from that source (pass FORCE deliberately); refuses a remote revision newer than the last recorded publish; runs the standard capability preflight against the freshly fetched remote state; refetches after the commit and verifies the body when `gdocs-verify-after-save` (default t); records the association and last revision in `gdocs-publish-registry-file`, and refreshes a synchronized buffer for the document, if one is open.

`gdocs-publish-preview` shows the conversion result without any network I/O. `gdocs-publish-check` compares the source against the published document and reports `:in-sync`, `:drift`, `:stale-revision`, or `:unpublished`.

### Buffer metadata

These properties are maintained on the top-level node of every synced buffer:

| Property         | Purpose                                       |
|------------------|-----------------------------------------------|
| `GDOC_ID`        | Identifies the remote document.               |
| `GDOC_TITLE`     | Stores the Google Drive document name. Body `#+title:` keywords remain Title-styled paragraphs and are pushable content. |
| `GDOC_REVISION`  | Staleness anchor — last known remote revision.|
| `GDOC_CONTENT_HASH` | Hash baseline used to detect local changes. |
| `GDOC_SYNCED_AT` | Timestamp of the last successful pull, push, or verified no-op.|
| `GDOC_TABS` | Number of tabs in the pulled multi-tab document. |
| `GDOC_IMAGE_LINKS` | Set to `shown` by a pull or push when the buffer shows the link of an image. Without it, a push that would remove image links is refused, because the buffer may have been pulled before gdocs-mode showed them. |

### Creating and renaming documents

`M-x gdocs-create` asks for a title, creates a Google Doc as `docs.new` does, names it and opens it. The document belongs to the signed-in account `gdocs-create-account`, the N of the browser's `/u/N/` URLs. Without an explicit account, Google can put it in another signed-in account.

`M-x gdocs-rename` renames the current buffer's document; `GDOC_TITLE`, the `#+title:` line of a multi-tab buffer and a file-less buffer's name follow. In a multi-tab buffer, editing the `#+title:` line also renames the document: it makes the buffer dirty, and the push renames it before the body, but only while Google still has the name of the last sync. If the document was renamed in Google Docs too, nothing is renamed and the push warns.

A rename sends the request the Docs editor sends, with the browser's cookies, and is confirmed by fetching the page again. With `gdocs-drive-oauth-token` set, it uses the Drive API instead.

## Configuration

| Variable                  | Default     | Purpose                                                  |
|---------------------------|-------------|----------------------------------------------------------|
| `gdocs-auth-function`     | `nil`       | Returns the HTTP auth headers (see above). **Required.** |
| `gdocs-push-backend`      | `ot-encode` | Push strategy; see [Push backends](#push-backends).      |
| `gdocs-verify-after-save` | `t`         | Refetch after a committed OT save and verify the body.   |
| `gdocs-docs-tab`          | `"t.0"`     | Google Docs tab identifier for `/save` and comment requests. |
| `gdocs-create-account`    | `0`         | Signed-in account (`/u/N/`) that `gdocs-create` creates documents in. |
| `gdocs-drive-oauth-token` | `nil`       | Optional OAuth token; renames then use the Drive API.    |
| `gdocs-publish-registry-file` | `~/.emacs.d/gdocs-publish-registry.el` | Source-file → document publication registry. |
| `gdocs-auto-sync-interval`| `5`         | Seconds between periodic background sync checks.         |
| `gdocs-log-level`         | `warn`      | One of `debug`, `info`, `warn`, `error`.                |
| `gdocs-session-file`      | `$XDG_CACHE_HOME/gdocs-mode/session.eld`, or `~/.cache/gdocs-mode/session.eld` | Where the persistent `/save` SID + request id are kept. |
| `gdocs-default-user-agent` | Firefox 138 on macOS | User-Agent sent with requests. |
| `gdocs-pull-flash-duration` | `0.8` | Seconds for the pull-change highlight fade. |
| `gdocs-pull-flash-steps` | `12` | Number of pull-change highlight fade steps. |

## Offline development tests

The conversion and synchronization helpers have an offline ERT suite backed
by sanitized synthetic OT, inline-image, and comments fixtures. It never
contacts Google, reads browser cookies, or mutates user buffers/files. The
default test target excludes the `integration` ERT tag:

```sh
make test
```

Offline tests load `test/gdocs-mode-test-request.el`, a test-only shim that
rejects network requests. It is not a bundled copy of request and cannot be
used for production byte-compilation or opt-in integration tests.

Production byte-compilation requires a real, compatible
[`request`](https://github.com/tkf/emacs-request) package (version 0.3.2 or
newer). Install it yourself and set `REQUEST_DIR` to the directory containing
its `request.el` or `request.elc`:

```sh
make byte-compile REQUEST_DIR="$HOME/.emacs.d/elpa/request-0.3.3"
make check REQUEST_DIR="$HOME/.emacs.d/elpa/request-0.3.3"
make space-path-check REQUEST_DIR="$HOME/.emacs.d/elpa/request-0.3.3"
```

No dependency is downloaded by these targets. A missing `REQUEST_DIR`, a
directory that does not contain request, or request older than 0.3.2 fails the
production compile with a diagnostic. `make check` also verifies those failure
cases and a successful real-request compile. The test suite and test-file
compilation load the offline shim separately after the production file has
compiled against real request.

Run `make space-path-check` to repeat all three commands through a temporary
symlink whose path contains a space.

Live integration testing is opt-in only. Neither `make test` nor `make check`
runs the `integration` ERT tag. To opt in explicitly, invoke the integration
target with the same real request package directory:

```sh
make integration REQUEST_DIR="$HOME/.emacs.d/elpa/request-0.3.3"
```

That target requires `REQUEST_DIR`, sets `GDOCS_MODE_RUN_INTEGRATION=1`, and
runs only tests tagged `integration`. The repository currently bundles no live
credential tests; it contains only a gated integration-category check so future
local live tests cannot run by default. Any such local test is responsible for
providing its own credentials.

Byte-compilation writes `gdocs-mode.elc` and `gdocs-mode-test.elc` to a fresh
directory under `$TMPDIR` (or `/tmp`), puts that directory first on the load
path, and removes it on success, failure, or interruption. It never writes
compiled files beside the source files, and `make check` serializes its test
and compilation prerequisites even when invoked with `make -j check`.

## Caveats

- **Cookie-only push.** The `/save` write path matches a real browser request
and requires browser-session cookie authentication. OAuth bearer tokens can be
used for reads but do not support `/save`; there is no hardened credential story
yet.
- **Format fidelity is best-effort.** Headings, paragraphs, inline emphasis, lists, tables, and code blocks round-trip.
- **Disclosed fallbacks, not silent loss.** Blocks the remote model cannot represent (quote/verse/center/example/special blocks, footnote definitions, horizontal rules, fixed-width lines) keep their text as ordinary content with a disclosed fallback instead of disappearing. Inline leaves (timestamps, entities, LaTeX fragments, footnote references, macros) are literalized in prose. Source-block language, the partial checkbox state `[-]`, and rich Google-only formatting such as font sizes have no faithful round trip.
- **Inline images are placeholders.** Image bytes are never downloaded. A push can delete an image, copy one already in the document, or upload a PNG or JPEG file that the buffer links to, see [Usage](#usage). It can also add, change or remove the link of an image. Other formats, such as GIF, SVG or WebP, are refused. An upload uses the browser-session cookies, like `/save`. `gdocs-publish-file` does not upload images: it publishes an image link, or an image that is a link, as a link, and discloses that fallback.
- **Comments**: a push sends new replies and resolves or reopens threads. It cannot start a new thread, edit or delete a comment, or post as anyone but you. Suggestions and column layouts remain out of scope.
- **Refused and rate-limited saves.** Google's `/save` endpoint answers a request it cannot apply with HTTP 550 and error 13: an empty save, a position past the final newline, or a style key Google does not define, such as the inherit flag `ts_tw_i` of text weight. The Docs editor never retries a 550, and neither does the mode: it reports that Google refused the save and that nothing was saved. Only a rate-limited save (HTTP 429), a rejected session token (HTTP 400), or a token another client rotated is retried. Before it sends a save, the mode refuses one that sets an inherit flag Google does not define. The mode persists a session SID to look like a single stable client; the endpoint reads that SID as a signed 64-bit integer and refuses one with the top bit set (HTTP 550 / err 13), so the mode only generates SIDs below 2^63 and replaces an out-of-range SID it finds in `gdocs-session-file`.
