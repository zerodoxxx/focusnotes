@_spi(Checks) import Core
import Darwin
import Foundation
import SQLite3

func checkReplacementWithPreservedMetadata() async throws {
    let base = try checkMakeDirectory("sync-replaced")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let note = vault.root.appendingPathComponent("Report.md")
    let cache = base.appendingPathComponent("index.sqlite")
    let stamp = checkDate(2026, 10, 13, 10, 0)
    func replace(_ text: String) throws {
        try Data(text.utf8).write(to: note, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: note.path)
    }
    try replace("originalword")
    do {
        let index = try SearchIndex(vault: vault, databaseURL: cache, calendar: checkCalendar())
        _ = try await index.sync()
        try replace("replacedword")
        let update = try await index.sync(noteIDs: ["Report.md"])
        let original = try await index.search("originalword")
        let current = try await index.search("replacedword")
        try require(!update.fullScan && update.stats.updated == 1 && original.isEmpty && current.count == 1,
                    "targeted sync missed a same-size replacement with preserved mtime")
    }
    try replace("restoredword")
    let reopened = try SearchIndex(vault: vault, databaseURL: cache, calendar: checkCalendar())
    let update = try await reopened.sync()
    let previous = try await reopened.search("replacedword")
    let current = try await reopened.search("restoredword")
    try require(update.updated == 1 && previous.isEmpty && current.count == 1,
                "startup sync missed a same-size replacement with preserved mtime")
    let stable = try await reopened.sync()
    try require(stable.updated == 0, "the replacement must only be indexed once")
}

func checkTargetedSyncUpdatesOnlyChangedNote() async throws {
    let base = try checkMakeDirectory("targeted-sync-update")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    try checkWrite("# A\n\nalphaword\n", to: vault.root.appendingPathComponent("A.md"))
    try checkWrite("# B\n\nbravoword\n", to: vault.root.appendingPathComponent("B.md"))
    try checkWrite("# C\n\ncharlieword\n", to: vault.root.appendingPathComponent("C.md"))
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: checkCalendar())
    _ = try await index.sync()

    try checkWrite("# A\n\nkiwiword\n", to: vault.root.appendingPathComponent("A.md"))
    try checkWrite("# B\n\nmangoword\n", to: vault.root.appendingPathComponent("B.md"))
    let result = try await index.sync(noteIDs: ["A.md"])
    try require(!result.fullScan && result.stats.updated == 1, "one changed note should refresh without a full scan")
    let kiwi = try await index.search("kiwiword")
    try require(kiwi.map(\.notePath) == ["A.md"], "targeted refresh should index the edited note")
    let mango = try await index.search("mangoword")
    try require(mango.isEmpty, "notes outside the targeted set must not be re-read")
}

func checkTargetedSyncRenameBothSides() async throws {
    let base = try checkMakeDirectory("targeted-sync-rename")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let original = vault.root.appendingPathComponent("A.md")
    try checkWrite("# A\n\nrenameword\n", to: original)
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: checkCalendar())
    _ = try await index.sync()

    try FileManager.default.moveItem(at: original, to: vault.root.appendingPathComponent("D.md"))
    let result = try await index.sync(noteIDs: ["A.md", "D.md"])
    try require(!result.fullScan && result.stats.removed == 1 && result.stats.added == 1,
                "a rename should remove the old row and add the new one without a full scan")
    let hits = try await index.search("renameword")
    try require(hits.map(\.notePath) == ["D.md"], "the renamed note should be findable only under its new path")
}

func checkTargetedSyncMidWriteKeepsRowAndReportsPending() async throws {
    let base = try checkMakeDirectory("targeted-sync-pending")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let note = vault.root.appendingPathComponent("M.md")
    try checkWrite("# M\n\noldmidword\n", to: note)
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: checkCalendar())
    _ = try await index.sync()

    try checkWrite("# M\n\nnewmidwordplus\n", to: note)
    await index.setNoteReaderForChecks({ _ in throw POSIXError(.EAGAIN) })
    let pending = try await index.sync(noteIDs: ["M.md"])
    try require(!pending.fullScan && pending.pendingNoteIDs == ["M.md"],
                "a note still mid-write should be reported as pending without a full scan")
    let old = try await index.search("oldmidword")
    try require(old.map(\.notePath) == ["M.md"], "a pending note should keep its previous row")
    let early = try await index.search("newmidwordplus")
    try require(early.isEmpty, "a pending note should not be indexed from a failed read")

    await index.setNoteReaderForChecks(nil)
    let retry = try await index.sync(noteIDs: ["M.md"])
    try require(retry.pendingNoteIDs.isEmpty && retry.stats.updated == 1, "the next pass should pick up the settled note")
    let fresh = try await index.search("newmidwordplus")
    try require(fresh.map(\.notePath) == ["M.md"], "the settled note should be indexed under its new text")
}

func checkTargetedSyncIndexesNewlyLinkedImage() async throws {
    let base = try checkMakeDirectory("targeted-sync-image")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let calendar = checkCalendar()
    let early = checkDate(2026, 10, 13, 10, 0)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    let textNote = vault.root.appendingPathComponent("N.md")
    let imageNote = vault.root.appendingPathComponent("O.md")
    try checkWrite("# Text\n\ntextword\n", to: textNote)
    try FileManager.default.createDirectory(at: vault.assetsURL, withIntermediateDirectories: true)
    try Data([1, 2]).write(to: vault.root.appendingPathComponent("assets/old.png"))
    try Data([3, 4]).write(to: vault.root.appendingPathComponent("assets/new.png"))
    try await writer.append(Capture(id: UUID(), createdAt: early, content: .image(assetPath: "assets/old.png"), source: CaptureSource()), to: imageNote, title: "Old")
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: calendar)
    _ = try await index.sync()
    guard let oldSnapshot = try vault.fileSnapshot(relativePath: "assets/old.png"), let oldData = oldSnapshot.contents else {
        throw CheckFailure.failed("targeted image fixture could not snapshot old.png")
    }
    try await index.setImageText(assetPath: "assets/old.png", text: "oldocr", fingerprint: SearchIndex.imageFingerprint(oldData))

    try await writer.append(Capture(id: UUID(), createdAt: early, content: .image(assetPath: "assets/new.png"), source: CaptureSource()), to: textNote, title: "Text")
    try Data([5, 6, 7]).write(to: vault.root.appendingPathComponent("assets/old.png"))
    let result = try await index.sync(noteIDs: ["N.md"])
    try require(!result.fullScan && result.newlyReferencedAssetPaths == ["assets/new.png"],
                "a note that newly links an image should report that asset")

    let scoped = try await index.assetsMissingText(recheckingAssetPaths: result.newlyReferencedAssetPaths, limitingTo: result.referencedAssetPaths)
    try require(scoped.contains("assets/new.png") && !scoped.contains("assets/old.png"),
                "scoped validation should inspect the newly linked asset and skip untouched ones")
    let unscoped = try await index.assetsMissingText(recheckingAssetPaths: [])
    try require(unscoped.contains("assets/old.png"), "unscoped validation should still find the changed asset")

    guard let newSnapshot = try vault.fileSnapshot(relativePath: "assets/new.png"), let newData = newSnapshot.contents else {
        throw CheckFailure.failed("targeted image fixture could not snapshot new.png")
    }
    let stored = try await index.setImageText(assetPath: "assets/new.png", text: "zebraocr", fingerprint: SearchIndex.imageFingerprint(newData))
    try require(stored, "OCR text for the newly linked asset should be accepted")
    let hits = try await index.search("zebraocr")
    try require(hits.map(\.notePath) == ["N.md"], "OCR text should be searchable from the note that links the image")
}

func checkTargetedSyncExternalNote() async throws {
    let base = try checkMakeDirectory("targeted-sync-external")
    defer { checkRemoveDirectory(base) }
    let home = base.appendingPathComponent("Home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let registryURL = base.appendingPathComponent("State/external-notes.json")
    let vault = Vault(root: home.appendingPathComponent("ProjectVault", isDirectory: true), externalNoteRegistryURL: registryURL, homeDirectoryURL: home)
    try vault.prepare()
    let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
    try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
    let now = checkDate(2026, 10, 13, 10, 0)
    let calendar = checkCalendar()
    let service = targetedSyncCaptureService(vault: vault, stateDirectory: base.appendingPathComponent("CaptureState", isDirectory: true), now: now, calendar: calendar)
    let capture = targetedSyncNoteCapture("/Desktop/Research/Registered", body: "externalbeforeword", now: now)
    let prepared = try await service.prepareNote(capture, calendar: calendar)
    _ = try await service.save(prepared)
    let registered = try vault.resolveNoteName("/Desktop/Research/Registered")
    try require(registered.id.hasPrefix("file://"), "registered HOME notes should be keyed by their file URL")

    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: calendar)
    _ = try await index.sync()
    try checkWrite("# Registered\n\nexternalafterwordplus\n", to: registered.url)
    let result = try await index.sync(noteIDs: [registered.id])
    try require(!result.fullScan && result.stats.updated == 1, "a registered HOME note should refresh without a full scan")
    let hits = try await index.search("externalafterwordplus")
    try require(hits.map(\.notePath) == [registered.id], "the refreshed HOME note should be findable by its registered id")
}

func checkTargetedSyncFallsBackWhenAmbiguous() async throws {
    let base = try checkMakeDirectory("targeted-sync-fallback")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let original = vault.root.appendingPathComponent("Case.md")
    try checkWrite("# Case\n\ncaseword\n", to: original)
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: checkCalendar())
    _ = try await index.sync()

    // Two steps keep the rename a real change on both case-sensitive and case-insensitive volumes.
    let temporary = vault.root.appendingPathComponent("case-temp.md")
    try FileManager.default.moveItem(at: original, to: temporary)
    try FileManager.default.moveItem(at: temporary, to: vault.root.appendingPathComponent("case.md"))
    let renamed = try await index.sync(noteIDs: ["case.md"])
    try require(renamed.fullScan, "a case-only spelling of an indexed note must force a full scan")
    let hits = try await index.search("caseword")
    try require(hits.map(\.notePath) == ["case.md"], "after the fallback only the current spelling should remain indexed")

    let unregistered = try await index.sync(noteIDs: ["file:///nonexistent/unregistered.md"])
    try require(unregistered.fullScan, "an unreadable note id must fall back to a full scan instead of throwing")

    try await checkTargetedSyncUnicodeDeletion()
    try await checkTargetedSyncUnicodeInsertion()
}

private func checkTargetedSyncUnicodeInsertion() async throws {
    let base = try checkMakeDirectory("targeted-sync-unicode-insertion")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let databaseURL = base.appendingPathComponent("index.sqlite")
    let index = try SearchIndex(vault: vault, databaseURL: databaseURL, calendar: checkCalendar())
    _ = try await index.sync()
    let composed = "\u{00E9}.md", decomposed = "e\u{0301}.md"
    let path = vault.root.path + "/" + composed
    let descriptor = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
    try require(descriptor >= 0, "create Unicode insertion fixture")
    let contents = "# Unicode\n\noldunicodeinsertionword\n"
    let written = contents.withCString { write(descriptor, $0, strlen($0)) }
    try require(written == contents.utf8.count && close(descriptor) == 0, "write Unicode fixture")
    // The requested deletion spelling can be dequeued before this file is recreated.
    let alternate = try await index.sync(noteIDs: [decomposed])
    try require(alternate.fullScan, "a new Unicode spelling should be resolved by enumeration")
    let initial = try await index.search("oldunicodeinsertionword")
    try require(initial.count == 1, "one Unicode note should be indexed")

    // Seed a preexisting byte-distinct duplicate as left by older versions.
    let stored = initial[0].notePath
    let twin = stored.utf8.elementsEqual(composed.utf8) ? decomposed : composed
    var database: OpaquePointer?
    try require(sqlite3_open(databaseURL.path, &database) == SQLITE_OK, "open fixture cache")
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = "UPDATE notes SET path = ? WHERE path = ?"
    try require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, "prepare legacy duplicate")
    defer { sqlite3_finalize(statement) }
    let bindTwin = twin.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    let bindStored = stored.withCString { sqlite3_bind_text(statement, 2, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    try require(bindTwin == SQLITE_OK && bindStored == SQLITE_OK && sqlite3_step(statement) == SQLITE_DONE, "seed stale spelling")
    sqlite3_finalize(statement)
    statement = nil
    let insert = "INSERT INTO notes(path,title,title_key,kind,mtime,size) SELECT ?,title,title_key,kind,mtime,size FROM notes WHERE path = ?"
    try require(sqlite3_prepare_v2(database, insert, -1, &statement, nil) == SQLITE_OK, "prepare legacy duplicate")
    let bindCurrent = stored.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    let bindOld = twin.withCString { sqlite3_bind_text(statement, 2, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    try require(bindCurrent == SQLITE_OK && bindOld == SQLITE_OK && sqlite3_step(statement) == SQLITE_DONE, "seed legacy duplicate")
    try checkWrite("# Unicode\n\nnewunicodeinsertionwordlonger\n", to: vault.root.appendingPathComponent(composed))
    _ = try await index.sync()
    let fresh = try await index.search("newunicodeinsertionwordlonger")
    let stale = try await index.search("oldunicodeinsertionword")
    try require(fresh.count == 1 && stale.isEmpty, "full sync keeps one current result and removes stale content")
    let rows = try await index.titleSuggestions(prefix: "Unicode")
    try require(rows.filter { $0.path == composed }.count == 1, "full sync removes legacy duplicate spellings")
    let ordinary = vault.root.appendingPathComponent("Ordinary.md")
    try checkWrite("# Ordinary\n\nordinarybefore\n", to: ordinary)
    _ = try await index.sync(noteIDs: ["Ordinary.md"])
    try checkWrite("# Ordinary\n\nordinaryafterlonger\n", to: ordinary)
    let edit = try await index.sync(noteIDs: ["Ordinary.md"])
    try require(!edit.fullScan && edit.stats.updated == 1, "ordinary edits stay targeted")
}

private func checkTargetedSyncUnicodeDeletion() async throws {
    let base = try checkMakeDirectory("targeted-sync-unicode")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let composed = "\u{00E9}.md"
    let decomposed = "e\u{0301}.md"
    let path = vault.root.path + "/" + composed
    // Use POSIX directly so Foundation does not normalize the filename before creation.
    let descriptor = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
    try require(descriptor >= 0, "create Unicode note with composed UTF-8 bytes")
    let contents = "# Unicode\n\nunicodedeletionword\n"
    let written = contents.withCString { write(descriptor, $0, strlen($0)) }
    let closed = close(descriptor)
    try require(written == contents.utf8.count && closed == 0, "write Unicode note")

    let ordinary = vault.root.appendingPathComponent("Ordinary.md")
    try checkWrite("# Ordinary\n\nordinarydeletionword\n", to: ordinary)
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: checkCalendar())
    _ = try await index.sync()
    let initial = try await index.search("unicodedeletionword")
    try require(initial.count == 1, "Unicode note should initially be indexed")
    let storedComposed = initial[0].notePath.utf8.elementsEqual(composed.utf8)
    let removed = path.withCString { unlink($0) }
    try require(removed == 0, "delete Unicode note")
    let result = try await index.sync(noteIDs: [decomposed])
    if storedComposed {
        try require(result.fullScan, "different Unicode byte spellings must force a full scan")
    } else {
        try require(!result.fullScan, "a filesystem-normalized spelling should remain targeted")
    }
    let unicodeHits = try await index.search("unicodedeletionword")
    try require(unicodeHits.isEmpty, "deleted Unicode note must not remain searchable")

    try FileManager.default.removeItem(at: ordinary)
    let ordinaryResult = try await index.sync(noteIDs: ["Ordinary.md"])
    let ordinaryHits = try await index.search("ordinarydeletionword")
    try require(!ordinaryResult.fullScan && ordinaryResult.stats.removed == 1 && ordinaryHits.isEmpty,
                "a matching deletion should remain targeted and remove its search results")
}

private func targetedSyncCaptureService(vault: Vault, stateDirectory: URL, now: Date, calendar: Calendar) -> CaptureService {
    let clock: @Sendable () -> Date = { now }
    let sessions = SessionStore(stateDirectory: stateDirectory, vault: vault, calendar: calendar, now: clock)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    return CaptureService(vault: vault, sessions: sessions, writer: writer, now: clock)
}

private func targetedSyncNoteCapture(_ name: String, body: String, now: Date) -> Capture {
    Capture(id: UUID(), createdAt: now, content: .note("# \(name)\n\n\(body)"), source: CaptureSource())
}
