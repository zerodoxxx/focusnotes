# Changelog

Last Updated: 2026-12-29 (previous commit: `9c98620`)

All notable changes to focusnotes are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Implemented Windows edition: a tray app for Windows 10 22H2 and Windows 11 (x64 and arm64) with the same capture, quick note, session and search features, Windows default shortcuts with rebinding, a first-launch Setup, bundled offline OCR, optional semantic search, and Velopack installs with signed-index updates. Windows x64 and arm64 installers and portable ZIPs first shipped in v0.1.5; the Mac app is unchanged.
- Selection and area captures can include a separate Markdown `Source` link to the current HTTP(S) address from supported browsers: Safari, Chrome, and Edge on macOS; Chrome and Edge on Windows when their address bar exposes a complete URL.
- On macOS, selection captures from Safari, Chrome, and Edge link to the selected passage, so the Source link scrolls the page to that text. Captures from a PDF in Preview or Skim link to the file, with the page number when the window title shows it. A capture that has only an app or window heading can take a `[Source](<url>)` line pasted under its marker.
- Passage links preserve the URL path, query, and anchor when replacing a directive. PDF page detection uses the viewer's page indicator rather than the filename. Windows reads macOS PDF-linked image captures with or without a page number as images for search thumbnails and OCR.
- Shared conformance fixtures (`conformance/`) that both the Swift reference and the Windows port must pass; regenerate with `swift run CoreChecks --write-conformance`.
- On macOS, **Move Last Capture…** moves the most recently saved selection or area capture to a picked note during the current app run.
- Folder paths in note names: a quick-note title such as `science/math/trigonometry` saves in that folder inside the notes folder, and a leading `/` (`/Desktop/ideas`) saves relative to your home folder. Missing folders are created. Notes saved in your home folder this way are tracked for search and file changes; the home folder itself is never scanned.
- Writing outside a session: **Write outside session** in the quick note (⇧⌘N; Ctrl+Shift+N on Windows) and **Quick-note Outside Session** (⌃⇧N; Ctrl+Shift+W) save a one-off note elsewhere, and **Capture Selection/Area Outside Session…** (⌃⇧C and ⌃⇧S; Ctrl+Shift+Q and Ctrl+Shift+G) open **Add to note…** immediately, where Escape saves to Inbox. The active session keeps running, and the menu-bar and tray commands work even when these shortcuts are unavailable.
- Folder shortcuts: up to 20 global shortcuts that open a quick note in a chosen folder or start or resume a session in `Sessions/<folder>/`. Set them up in **Folder Shortcuts…** on macOS, or in **Settings… → Folder Shortcuts**, Setup or the tray's **Folder Shortcuts** submenu on Windows.
- **Choose Notes Folder…** in the menu-bar and tray menus, at first launch on macOS, and in Setup and **Settings… → General** on Windows. The folder must be writable, and a change applies after a restart (a folder chosen at first launch on macOS is used immediately). Each notes folder keeps its own sessions, drafts, pending saves, pins, folder shortcuts and search index; settings and downloaded models are shared. Existing notes are not moved.
- Renaming a session from the duplicate-session picker: ⌘↩ (Ctrl+Enter on Windows) renames the highlighted session's file and title heading in place and resumes it. Pins, pending captures and search follow the new path.
- Personal thoughts on captures: attach a thought to a capture from its success toast (**Add a thought**) or from search with ⇧Return (Shift+Enter on Windows). Thoughts can be edited later, and closing the editor keeps an unsaved draft until you quit.
- Thought saves retain drafts when the capture excerpt has an unclosed code fence, and submitted saves are included in the shutdown drain.
- A thought is stored in the capture's block after the excerpt, as a `<!-- thought:… -->` marker followed by **My thought**.

### Changed

- A quick note whose title names an existing note at that exact path (or `Inbox`) now appends to it instead of creating `Title 2.md`, and the toast says "Note added". **Save as New Note** (⌥⌘↩; Ctrl+Alt+Enter on Windows) still creates a numbered note, and the editor footer says **Adding to <note>** when a save will append.
- The **Write a Note…** menu and tray command is now called **Quick-note**.
- On macOS, the quick-note title and save caption stay visible; the caption says **Adding to <note>** (and the latest section when present), **Creating a note in <folder>** for folder quick notes, or **Creating a note** otherwise. These replace the old **Add to note** and **Create note** footer captions. Capture toasts name their destination and section. Windows is unchanged.

### Fixed

- On Windows, session recovery during startup keeps the session selected in the tray. Staging a capture no longer freezes the UI while another save is busy. Its notification follows the capture through a session rename and says “Captured” if the destination cannot be verified. A successful save outside the session still confirms the destination.
- macOS: a failed write while creating a session note or `Inbox.md` (for example, on a full disk) no longer leaves a cut-off heading such as `# Fo` that then became the note's title. The new file is removed, so a retry writes the whole heading.
- macOS: a note that an editor saves while focusnotes lists notes no longer drops out of capture routing and session matching, which could create a duplicate note. It is read again; one that keeps changing stays listed under its file name, so session matching by file name still finds it. Hard links, symlinks and unreadable files are still not listed.
- macOS: a failed capture save no longer also fails the next quick-note save or keeps the quick-note editor from opening; the capture's own failure is still reported.
- macOS: reopening the note picker for a capture kept for retry while the quick-note editor can't close (its draft failed to save) no longer drops the retry warning. The warning comes back with the draft error, so the capture shortcut can reopen the picker once the editor closes. A note picked in the several-notes chooser is saved even if the editor can't close.
- macOS: a search, note picker or quick-note panel requested during a selection capture now appears only after the selection is read, so the clipboard fallback's ⌘C can't land in that panel and report "No text selected".
- macOS: quitting while the app is still launching no longer starts the initial index scan during shutdown.
- Windows: after a second failed update apply, the next launch now deletes the downloaded package for that version, and any damaged package, so Retry downloads it again instead of reusing the failing package. Readable packages of other versions are kept, and a package that can't be deleted is logged without hiding the "Update failed" state.
- Windows: trusted update keys are now separated only by commas; `;` and new lines no longer separate them.
- Windows: an exception in a vault-change observer is now written to the app log instead of being ignored.
- Windows: a failed note append (for example, a full disk or a dropped network vault) no longer leaves a typed note's marker without its body. The append is truncated back to the note's original length, so the retry writes the whole note.
- Windows: when a recovered copy of a note can't be moved back in place, an append now fails and the capture is kept for retry instead of starting a new note holding only the new capture that hid the old one.
- macOS: starting, resuming or ending a session no longer shows an error when only the search-index update afterwards fails; the session change and its toast stand.
- macOS: a quick note, subheading or session name submitted while the app was busy is no longer dropped when the app quits; it is saved or applied during the five-second quit drain if it starts before that deadline. An ambiguous session name submitted then is logged rather than started.
- macOS: one note changing while the search index syncs no longer aborts the whole sync; that note keeps its existing results and is picked up by the next sync, and deleted notes are still removed.
- macOS: a capture no longer fails with "Operation not permitted" when its note is replaced by an editor's save while the capture waits; it retries against the current file. If a session rename moves the note away instead, the capture fails and stays in the recovery journal rather than recreating the old note.
- macOS and Windows: after a quick note or subheading failed to save, the quick-note editor would not open again and showed "Couldn't save pending capture" each time. It now opens with the kept draft.
- macOS: a capture kept after a failed chosen-note save is no longer saved to the default destination by a later toast, search or session change; it stays pending until retried. A newer capture first saves a retry-pending one to its default destination with a notice, and the capture shortcut reopens the chooser only while the retry warning is visible. A failed append now reports the original write error even when rollback fails.
- Windows: note titles, chosen-note names and session names containing `:` (for example `TODO: call Bob`, `Re: budget` or `Standup: Q3`) no longer fail with a reserved-name error. They are saved with `-`, as on the Mac, and match an existing note's heading. `?`, `*`, `"`, `<`, `>` and `|`, which Windows can't store in a file name, are also saved as `-`; the title keeps the typed characters. Device names, trailing periods and drive paths such as `C:\Notes\a` are still rejected.
- Windows: an antivirus scanner or indexer briefly holding a just-staged capture's journal record no longer fails the save with "Couldn't save capture"; state-file replaces and journal-record deletes retry for up to 10 seconds.
- Windows: when a note replace removes the note and cannot put the new copy back, the kept `.recovered-` copy is restored (never over an existing file) by the startup sweep (vault roots only), the next note append, or session rename recovery, and the event is written to the app log. Copies of state files (`session.json`, the external-note registry) are kept for manual recovery only. Very long note names and case-only mismatches are not auto-restored.
- Windows: a capture whose chosen note title could not be prepared (for example `..` or `CON`) was saved to Inbox or the session anyway while the toast said “Couldn't save capture”, and retrying duplicated it. It now stays pending and the toast says “Couldn't save to that note” with “Capture kept”. No toast, search or session change saves it to the default destination. The capture shortcut or Escape on the picker brings the choice back, a newer capture first saves it to its default with a notice, and quitting saves it there.
- macOS: a capture title now matches notes directly under the vault root, then sessions, instead of the first matching note in any folder or in your home folder. **Behaviour change:** a bare title that matches only a nested or home note now creates a root note; use the note's path (`archive/ideas`, `/Desktop/ideas`) or pick it in the title picker, which now saves to exactly the note picked. When several notes in a tier share the title, a chooser lists their paths instead of the first one being used.
- Windows: a capture title now matches notes directly under the vault root, then sessions, as on the Mac, instead of the first match at any depth. **Behaviour change:** a bare title that matches only a nested or HOME note no longer reaches it and creates a root note; use the note's path (`archive/ideas`, `/Desktop/ideas`) or pick it from the title picker. Several matches in a tier no longer silently take the first: the capture is kept and a toast asks for a path. `pros / cons`, `TODO/` and URLs keep a flat file name instead of failing or nesting.
- Windows: the title picker saves a picked suggestion to that exact note and shows the path for nested, HOME and same-titled notes, so notes sharing a heading (such as `Biology.md` and `Biology 2.md`) can each be chosen.
- Windows: starting, ending, resuming or renaming a session, a folder session shortcut and a subheading now wait for a capture still being acquired, so it can't be saved to Inbox or the next session after the session changes.
- Windows: retyping a subheading that failed to save no longer writes it twice when the app quits.
- macOS: Save as New Note on a title already at the file-name length limit (about 120 characters, fewer for CJK and emoji) no longer hangs the app; the number is kept by shortening the title, as on Windows.
- macOS: a subheading that failed to save and was then typed again is no longer written twice when the app quits.
- macOS and Windows: a folder Quick Note shortcut now behaves like a standalone quick note in that folder. The title shows the folder until you type, then the note name; the footer reads Create note or Add to note for the name in that folder instead of always Add to note, and Save as New Note makes a numbered copy there instead of appending.
- macOS: pinning or unpinning a note no longer erases the other pinned notes when the pin file can't be read. The change fails instead, and the pins stay as they were.
- Windows: pinning or unpinning a note no longer erases the other pinned notes when the pin store can't be read. The change fails instead, and the pins stay as they were.
- Windows: turning off semantic search no longer lets indexing, search or warm-up create the embedding client after it is turned off, which could then start the embedding helper.
- Windows: the Shortcuts status now counts every shortcut action. It used to count seven, so it read Off once seven shortcuts were turned off, even with others still working.
- Windows: Reset to defaults in the Shortcuts panel now shows the reason when saved folder shortcuts can't be read or conflict with the defaults, instead of an unhandled error.
- macOS: renaming a session now saves the same start time that the rename reports. Before, the saved session could differ from the reported one, so it could show a different start time after a relaunch.
- macOS: a session rename completed from its saved record after an interruption now rejects an invalid new name with the same checks as a typed rename, instead of applying it.
- macOS and Windows: an assets folder written in another case, such as `ASSETS/`, is now recognised as assets, so changes there no longer trigger a full asset check.
- macOS and Windows: asset rechecks now match the watcher's path case-insensitively, so a same-size, same-mtime replacement under a differently cased folder is re-OCR'd.

## [0.1.0] - Unreleased

First binary release. Apple silicon, macOS 14 Sonoma or later.

### Added

- Drag-to-install DMG with a SHA-256 checksum file (`SHA256SUMS.txt`) for verification.
- In-app download of the optional semantic search models, with pinned SHA-256 checks, resume and cancel.
- A permission guide panel that opens the right System Settings pane and helps add focusnotes to the Accessibility and Screen Recording lists.
- Automatic updates through Sparkle, with EdDSA-signed update archives and an opt-in daily check.
- Stable signing for release builds, so Accessibility and Screen Recording grants survive updates.
