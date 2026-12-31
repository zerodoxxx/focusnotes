# focusnotes reference

Last Updated: 2026-12-29 (previous commit: `a4f0e72`)

This guide covers capture, note storage and the quick-note editor. For setup, see [installation and shortcuts](getting-started.md).

## Capture and storage

The regular capture shortcut saves in one step. A staged toast says “Added to <session> › <section>” when the active session note has a `## ` subheading, or “Added to <session>” otherwise; without a session it says “Saved to Inbox”. The saved toast says “Saved to <note> › <section>”, or “Added to … · <session> still active” for outside-session captures. Pressing a capture shortcut again while its toast is visible chooses the destination note.

**Move Last Capture…** appears in the macOS menu bar after **Capture Area Outside Session…**. It is enabled after a selection or area capture is saved during this app run and is not remembered after relaunch. It opens a “Move capture to…” picker (choose a note from its list; an unknown typed name shows “Choose a note from the list”). The move carries the capture and following annotations up to the next capture, note, subheading, or section. Headings in the original selection stay with it. If edits make a heading boundary ambiguous, including immediately before a capture or subheading marker, or the source is read-only, the move is refused. The `### source` heading stays in the old note while other captures remain under it. Image links are rewritten for the new note folder, the PNG remains in `assets/`, and image examples inside matched inline code spans, including spans across lines, or fenced code remain unchanged. Escaped or unmatched backticks do not start an inline code span. The active session continues, and section lookup uses the managed note reader. Success says “Moved to <note> › <section>”.

Each successful move to another note keeps the entire source note as it was before the move in a uniquely named hidden `.note-*.pending` file beside the source. These files remain until you remove them. They can contain private or deleted text, consume storage, and sync with your vault. To inspect one, open the source folder in Finder and press **Command-Shift-period** to show hidden files. Copy the intended pending file outside the vault and give the copy a `.md` extension to read it. Check the source note, destination note and recovery copy before removing anything. When no move is in progress, move only the intended pending file to Trash. Avoid deleting pending files in bulk. Synced copies or version history may retain the contents after removal.

The move checks for conflicting edits during cleanup and rollback and preserves notes when it cannot safely undo its changes. If a rollback cannot safely complete, “Couldn’t move capture” asks you to check both notes for copies. When a verified hidden `.note-*.pending` recovery file is available, an alert shows its path and offers **Reveal in Finder**. If the original note is available only in memory, **Save As…** offers a way to save a copy. You can retry after cancellation or a save failure, or explicitly confirm discarding the in-memory copy. While the capture toast is visible, the command opens its existing destination picker instead.

To choose before saving, use **⌃⇧C** for selection or **⌃⇧S** for an area. These outside-session
shortcuts open **Add to note…** immediately, with note suggestions. A chosen title routes to an
existing root note, then a matching session title, then Inbox, or a new root note; nested notes
need their folder path and home notes a `/` path, as in the re-press picker. Escape saves the capture to Inbox. The shortcuts
also work without a session. A current session stays active and the toast names it alongside the
destination; the next normal capture still goes to the session.

Captures append to plain Markdown compatible with Obsidian: `#` contains the note title;
`##` is a user subheading, and `###` identifies a source. A source heading
appears on the first capture, when the source changes, or after an intervening
Markdown heading outside fenced code. Timestamps and app metadata live in
invisible markers; browser captures add a separate `Source` link when available:

```markdown
# Inbox

### System Design
<!-- capture:a1b2c3d4-0000-4000-8000-000000000001 at=2026-10-14T13:04:58+05:30 app="Safari" -->

[Source](<https://example.com/design>)

First paragraph.

<!-- capture:a1b2c3d4-0000-4000-8000-000000000002 at=2026-10-14T13:05:10+05:30 app="Safari" -->

Second paragraph.

## Tradeoffs
<!-- subheading:a1b2c3d4-0000-4000-8000-000000000003 -->

### System Design
<!-- capture:a1b2c3d4-0000-4000-8000-000000000004 at=2026-10-14T13:05:25+05:30 app="Safari" -->

Third paragraph.
```

When a selection or area capture comes from a supported browser whose native
accessibility interface exposes its complete address-bar value, the capture
block includes a separate `[Source](<...>)` Markdown link immediately before
the content. Only HTTP(S) addresses are accepted. The app reads the exposed
address bar, not page contents or selected text; if the browser or address bar
is unsupported, inaccessible, or does not expose a complete URL, the capture
still saves without the link. A focused address field is skipped because it may
contain an unsubmitted edit rather than the current page address. On macOS, the supported browsers are Safari,
Chrome, and Edge. On Windows, Chrome and Edge are supported when UI Automation
exposes the English **Address and search bar** control and a complete HTTP(S)
value. Firefox is not supported on either platform.
Chrome may hide part of its address by default; right-click the address bar and
choose **Always show full URLs** to expose the complete URL when needed. ([Chromium's explanation](https://blog.chromium.org/2020/08/helping-people-spot-spoofs-url.html))
([Sources/CaptureKit/FrontmostContext.swift](../Sources/CaptureKit/FrontmostContext.swift), [windows/src/CaptureApp.Platform/Context/FrontmostContext.cs](../windows/src/CaptureApp.Platform/Context/FrontmostContext.cs), [Sources/Core/CaptureFormat.swift](../Sources/Core/CaptureFormat.swift), [windows/src/CaptureApp.Core/CaptureFormat.cs](../windows/src/CaptureApp.Core/CaptureFormat.cs))

Browser suffixes are removed from source titles; empty titles fall back to the
app, then “Unknown source”. Legacy dated capture blocks remain readable and are
never rewritten. Session notes can live at any depth under `Sessions/`. A unique
bare-name match resumes at its full path; several matches open a newest-first
picker with title, path, and modified date. Return resumes the highlighted session;
⌘↩ (Ctrl+Enter on Windows) opens a rename field with its current title selected.
Return confirms the rename and resumes the session; Escape returns to the picker.
Renaming changes the filename and title heading in the same folder, preserving the
remaining Markdown and relative image links. Names use session filename cleanup,
cannot contain folder separators, and cannot replace another file, including a
case-insensitive match. Pins, pending captures, and search follow the new path.
The heading rewrite uses an atomic replacement rather than truncating the note.
A slash-qualified name such as
`archive/Standup` resolves directly under `Sessions/`; a missing qualified name
creates that nested path. Escape cancels without changing session state. Existing
dated session notes can also resume in place. Images stay in `assets/`, with
relative `../assets/` links from session notes.

On both platforms, automatic captures use the active session or Inbox without
reading note headings. A qualified path resolves directly. A bare capture title
looks up headings in the vault root and under `Sessions/`, while session lookup
reads only session headings. These routes still validate the external-note
registry. A default capture can be prepared for recovery while the vault is
unavailable. Saving it still requires a valid, writable destination.

A capture or standalone quick note named `science/math` appends to an existing
`Science/Math.md`. If an existing folder cannot be read, preparation stops
before recording a destination with unverified casing. Retry when access
returns. A session named `science/math` resolves separately under `Sessions/`
and resumes `Sessions/Science/Math.md` if it exists.

### Quick-note paths

A standalone quick note's derived title can include slash-separated folders.
Relative paths are under the vault, so `science/math/trigonometry` saves to
`<vault>/science/math/trigonometry.md`. A leading `/` resolves from the user's
home folder: `/Desktop/science/math/trigonometry` saves to
`~/Desktop/science/math/trigonometry.md`. Missing folders are created. Folder
and existing filename matching is case-insensitive, and saving to an existing
note appends the typed note to that file. Every valid unprefixed slash-separated
name is folder syntax, including ambiguous prose or dates such as
`pros/cons of X` and `10/18 standup`. For relative names, URLs, trailing/repeated
separators, and whitespace adjacent to a slash use the legacy flat filename cleanup;
malformed leading-slash HOME paths retain strict validation.

Sessions keep their `Sessions/` namespace: a quick note saved while a session is
active appends to that session note unless **Write outside session** is selected.
That action uses the same standalone paths described above without ending the session. A quick note opened
by a folder Quick Note shortcut also skips the session: its typed name is saved inside the shortcut's folder
(a Browse destination still wins), and the folder stays with the draft until it is saved or discarded. Paths containing traversal
components such as `..`, paths that cross a symbolic link, and leaves beginning
with `~$` are rejected. The vault's `assets/` destination is reserved, matched
case-insensitively; a home-relative path that resolves inside that directory is
also rejected. Paths are limited to 32 components and 900 UTF-8 bytes.
Vault notes are discovered recursively below the vault, with hidden files and
the root-level directory named `assets` excluded case-insensitively; nested
directories named `assets` remain ordinary note folders. Before writing to an
external destination, Focusnotes records its exact HOME-relative Markdown path
in a durable registry so journal replay can reuse the destination. The registry
caches a validated path snapshot and generation, invalidated when its file or
parent changes. At startup, safely readable notes at registered paths join the
vault's discovered notes; missing or unreadable paths are skipped.
Search indexes those paths, and the watcher monitors existing parent directories
of registered external notes using bounded vnode sources; recursive FSEvents is
limited to the vault. Missing parents are observed from their nearest existing
ancestor, and only the registered paths are rechecked on an event. If the registry
is malformed, unsupported, or unsafe, its bytes are preserved, external notes are
hidden from search and new external saves are refused with a warning. Vault notes
remain usable; a valid registry recovery restores external indexing and watching.
Focusnotes does not scan HOME to discover external notes.

Area OCR uses preferred supported languages with accurate recognition and
language correction. Classification has a 1.5-second budget: slower OCR stages
an image and continues in the background to make it searchable. The acquisition
lock covers interactive selection only; captures still commit in acquisition
order. Captures, typed notes, and subheadings are journaled before append and replay without
duplication. No polling or recurring timers run while idle.


## Quick-note editor

Press **⌥⇧N** or choose **Quick-note** to type Markdown with live inline
preview. At rest the panel shows only your text; hover it for the top buttons (close,
open as note, actions ⌘K, browse ⌘P, new ⌘N) and the footer. ⌘P browses pinned and recent
notes (↩ write there, ⌘↩ open, ⌥↩ reveal), ⇧⌘P pins the destination note (app state, never
written into the Markdown), and ⌘O saves like ⌘↩ then opens the note in your default
Markdown app. ⌘N saves and opens a blank note. During a session, **Write outside session** in Actions
(⇧⌘N) toggles standalone routing for this note. The title shows its resolved destination, Browse can
still choose an existing note, and Save as New Note and pin-on-save work as usual. Choose the action
again, or press ⌘N on a blank editor, to restore the session destination. **⌃⇧N** (or **Quick-note Outside
Session**) opens the panel with Write outside session already on; ⇧⌘N switches it back to the session, and ⌘N on a
blank editor keeps it outside. Without a session it behaves like ⌥⇧N. Saving or closing clears the
choice; closing keeps the draft text, and the next quick note or normal capture uses the session.
The caret and selection lines show dimmed syntax; other lines render
without the syntax. Bullets display as •, and clickable task boxes support undo.
The stored text stays Markdown. ⌘↩ (including keypad Enter) saves and appends to
the active session by default. The footer says “Adding to <note>” for a selected note, active session, or typed title that resolves to an existing note; for a selected note or the active session it appends ` › <latest section>` when that note has a `## ` subheading. A folder quick note otherwise says “Creating a note in <folder>” using the folder's last path component, and other new notes say “Creating a note”. Its name comes
from the first non-empty line with Markdown removed, or “Note yyyy-MM-dd HH.mm”
if nothing remains. An unqualified name keeps the 60-character display-title cap
(then “…”). A path is parsed before display truncation: each component is cleaned
and bounded to 120 characters and 220 UTF-8 bytes, while the displayed title is
its sanitized final component, capped at 60 characters. Slashes in the name
select the note's folder path as described above. An ordinary
first line equal to the untruncated title is omitted from the body; lists, tasks,
quotes and code stay intact. Captures and subheadings still use Inbox without a
session. Return inserts a new line and continues lists (removing an empty marker);
Shift+Return inserts a plain newline, and Tab/Shift+Tab indent/outdent list items.
Return during IME composition goes to the input method. Escape or
clicking outside keeps an atomic `draft-note.json` (text, pin intent and any
folder-shortcut folder) in the app state directory, restored next time; an older
`draft-note.md` is still read and is replaced on the next draft write. Paste is plain text; ⌘Z/⇧⌘Z undo/redo. A pending capture saves
first. Typed notes have invisible timestamped `<!-- note:… at=… -->` markers,
appear with their note title and time in keyword and semantic search, and do not change the capture
source. A heading typed in a note makes the next capture repeat its source heading.
Successful saves clear the draft; empty input clears it without appending.
New notes show “Note created” with their title; session appends show “Saved to <session>” with the note's first line,
and appends to another existing note (or Inbox) show “Note added” with the note's first line.
An outside-session save names the target and the still-active session, for example
“Saved to Biology · Thermo still active”.
The journal retains the chosen path and original draft, so recovery reuses the
same file and clears the draft after saving, including when the title line was removed.

## Session review

Choose **Review Current Session** in the menu bar or Windows tray to open the active session
directly. **Review Session…** lists all session files by most recent edit and preselects the active
one. Filter by title or folder, select the path and press Return. Reviewing a different session
leaves your capture destination unchanged.

| Action | macOS | Windows |
| --- | --- | --- |
| Jump from a session search result to its capture | ⌘R | Ctrl+R |
| Move to the previous or next capture in review | ⌥↑ or ⌥↓ | Alt+↑ or Alt+↓ |
| Refresh the open review | ⌘R | Ctrl+R |
| Close review | Esc | Esc |

**By source** brings clips from the same article or PDF together. When the group's heading
scrolls out of view, the header shows the source. **By time** lists captures and typed notes
from oldest to newest. Switching views keeps your place in the same Markdown file. A search
match stays highlighted even when you scroll on to other entries.

The review stays open while you work in another app. A normal capture temporarily hides it.
On macOS it returns behind any open thought editor. On Windows, if a capture starts while
review is loading a source or thought, the action waits until capture finishes and checks the
entry again. A missing or changed source warning waits while you choose where to save a pending capture.
After a new capture saves to this file, choose **New captures available** on Windows or **Refresh**
beside that notice on macOS. **Session changed** indicates another edit. You can also refresh
with the keyboard at any time. If the file is unavailable, the last readable review stays visible.

Web links show a readable section name when the saved URL supplies one. Otherwise choose
**Open passage** or **Open source**. **Open PDF** uses your default reader. With a saved page,
FocusNotes requests that page in Skim on macOS or SumatraPDF, Acrobat, Acrobat Reader, Edge or
Chrome on Windows when it recognizes the default reader. Other readers open the document normally.
The saved page number remains visible for reference. If an editor changes the source link while
review is open, check the updated destination before opening it again. If you remove an excerpt
in Markdown, leave the source line in place to keep the link and any saved page number in review.

An unlinked capture shows its window title, app or **Unknown source**. A missing screenshot keeps
its thought and source visible. **Add a thought** and **Edit thought** save under the original
capture and refresh the review. Escape in the editor keeps your draft until quit. Reopen the
same capture from search or review to resume it, even if you started from the capture toast.
Each copy of a session file has its own drafts.

## Search index

The app links macOS's system SQLite and checks for FTS5 when the search index opens. macOS 14 ships SQLite 3.43 or
newer. The index uses no triggers, which avoids the FTS5-in-trigger issue in SQLite versions before 3.44.

## Windows differences

The implemented Windows edition writes the same files as the Mac app: the same Markdown, hidden markers, `Inbox.md`, `Sessions/`, `assets/` and state-file schemas, so a vault can move between the two. Current GitHub releases include Windows installers for x64 and arm64. This section lists where behaviour differs. Everything above applies unless stated here.

- **Keys.** Ctrl replaces ⌘ in the quick note (Ctrl+Enter saves, Ctrl+K Actions, Ctrl+P Browse, Ctrl+N new, Ctrl+Shift+N Write outside session while a session is active, Ctrl+O open as note, Ctrl+Shift+P pin, Ctrl+Shift+C copy Markdown, Ctrl+Shift+Backspace discard) and Alt+Enter replaces ⌥↩ ("Show in File Explorer"). The global shortcuts use Alt+Shift, matching the Mac's Option+Shift modifier pair, plus Q, G, F, A, W, H and E (selection, area, search, session, write, subheading, notes folder). Outside-session captures use Ctrl+Shift+Q for selection and Ctrl+Shift+G for an area; Ctrl+Shift+W opens the quick note outside the session. All global shortcuts can be rebound in Settings.
- **Paths.** The vault defaults to `Documents\focusnotes` and app state to `%LocalAppData%\com.zerodoxxx.focusnotes`. In a note name, `/` and `\` both separate folders, and a leading `/` resolves from `%USERPROFILE%` instead of the home folder. External-note registry entries are stored `/`-separated and home-relative, as on the Mac. A path that crosses a symbolic link, junction or other reparse point is rejected where the Mac rejects symlinks. Paths longer than 260 characters work.
- **Reserved names (DV7).** Windows file-name rules are applied on top of the Mac's. File names replace `<`, `>`, `"`, `|`, `?` and `*` with `-`, as both editions do for `:`, so a note titled `Why?` is saved as `Why-.md` with the heading `# Why?`, and `TODO: call Bob` as `TODO- call Bob.md` on both. After that cleanup, a component is rejected if it is a device name (`CON`, `PRN`, `AUX`, `NUL`, `COM1`-`COM9`, `LPT1`-`LPT9`), also with an extension such as `con.txt`, or ends with a period. A drive path such as `C:\Notes\a` is rejected rather than saved as a `C-` folder in the vault. Rejection uses the same message as the Mac's reserved-name errors. The Mac accepts these names and keeps `<>"|?*` in file names.
- **Selection capture (DV2, DV6, DV8).** Capture reads the selection through UI Automation. Only if that fails, and only when the clipboard fallback is turned on, it briefly sends Ctrl+C to the app and restores the clipboard. It waits up to two seconds for you to release the shortcut keys naturally, proceeding as soon as they are up. Switching to another app during that wait cancels capture. The fallback aborts without injecting if modifier keys remain held at the deadline ("Release the shortcut keys and try again"), or if the clipboard holds more than 64 MB or a format that cannot be copied safely ("Couldn't capture selection" with "Your clipboard is too large to restore safely"). The clipboard is restored only if nothing newer was copied in the meantime. The target app's own copy can still appear in Windows clipboard history. Apps running as administrator cannot be read: the toast "Can't capture from apps running as administrator" points to Capture Area.
- **OCR.** Windows area OCR uses RapidOcrNet's bundled PP-OCRv5 Latin models and starts English-first. The Mac's preferred-language model selection is not part of this POC; reading order, paragraph joining and the 1.5-second classification budget remain shared behavior.
- **Search index.** Windows uses bundled SQLite with FTS5 through `Microsoft.Data.Sqlite` and the same ranking as macOS. For ordinary edits, the watcher checks the reported paths and their parent directories. Search checks file identity and change time to catch edits and replacements that preserve a note’s size and modification time. OCR checks images referenced by the affected notes or reported by the watcher. If an editor locks a note, search keeps the last indexed version while FocusNotes retries up to five times, then scans again. Launch, lost events, conflicting filename spellings and hard-link changes also trigger broader scans. For registered notes outside the vault, only registered paths are checked.
- **Semantic search.** The opt-in downloads only the model files (about 455 MB), because ONNX Runtime is bundled. Image embedding waits for AC power and battery saver off; Windows has no thermal state, so the helper runs with EcoQoS, below-normal priority and background I/O instead.
- **Additions.** Setup, Settings, start at login (on by default), single instance, and log files in the state directory's `logs` folder. See [DESIGN.md](../DESIGN.md#windows-edition).
