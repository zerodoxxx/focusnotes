@_spi(Checks) import Core
import Foundation
import Darwin

func checkCaptureMoves() async throws {
    func verify(_ value: Bool, _ message: String) throws { try require(value, message) }
    let base = try checkMakeDirectory("capture-moves")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    let calendar = checkCalendar()
    let now = checkDate(2026, 10, 13, 10, 0)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    let sessions = SessionStore(stateDirectory: base.appendingPathComponent("State"), vault: vault,
                                calendar: calendar, now: { now })
    let service = CaptureService(vault: vault, sessions: sessions, writer: writer, now: { now })
    func note(_ path: String) -> Destination {
        Destination(url: vault.root.appendingPathComponent(path + ".md"), title: path, kind: .note)
    }
    func save(_ id: UUID, _ body: String, to destination: Destination) async throws {
        let capture = Capture(id: id, createdAt: now, content: .text(body), source: CaptureSource(appName: "Safari"))
        _ = try await service.save(PreparedCapture(capture: capture, destination: destination))
    }
    let raceSource = note("Race source"), raceTarget = note("Race target")
    let raceID = UUID()
    try await save(raceID, "race body", to: raceSource)
    try checkWrite("# Race target\n", to: raceTarget.url)
    let oldTarget = try Data(contentsOf: raceTarget.url)
    await writer.setBeforeCaptureMoveRemoval { _ in try oldTarget.write(to: raceTarget.url, options: .atomic) }
    do {
        _ = try await service.moveCapture(id: raceID, from: raceSource, to: raceTarget)
        throw CheckFailure.failed("destination replacement must fail")
    } catch {
        if error is CheckFailure { throw error }
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try checkRead(raceSource.url).contains("race body"), "destination replacement retains source")

    let duplicateSource = note("Duplicate race source"), duplicateTarget = note("Duplicate race target")
    let duplicateID = UUID()
    try await save(duplicateID, "duplicate race body", to: duplicateSource)
    try checkWrite("# Duplicate race target\n", to: duplicateTarget.url)
    let duplicateOldTarget = try Data(contentsOf: duplicateTarget.url)
    try await save(duplicateID, "duplicate race body", to: duplicateTarget)
    await writer.setBeforeCaptureMoveRemoval { _ in try duplicateOldTarget.write(to: duplicateTarget.url, options: .atomic) }
    do {
        _ = try await service.moveCapture(id: duplicateID, from: duplicateSource, to: duplicateTarget)
        throw CheckFailure.failed("replacement of identical destination must fail")
    } catch {
        if error is CheckFailure { throw error }
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try checkRead(duplicateSource.url).contains("duplicate race body"), "identical destination replacement retains source")

    // Successful moves retain the displaced source inode for manual recovery.
    for identical in [false, true] {
        let folder = identical ? "Retained duplicate" : "Retained append"
        let source = note("\(folder)/Source"), target = note("\(folder)/Target")
        let laterTarget = note("\(folder)/Later")
        let id = UUID(), body = identical ? "retained duplicate body" : "retained append body"
        try await save(id, body, to: source)
        let original = try Data(contentsOf: source.url)
        var originalStat = stat()
        try verify(stat(source.url.path, &originalStat) == 0, "retained source identity is available")
        if identical { try await save(id, body, to: target) }
        _ = try await service.moveCapture(id: id, from: source, to: target)
        let sourceAfter = try checkRead(source.url), targetAfter = try checkRead(target.url)
        try verify(!sourceAfter.contains(body) && targetAfter.contains(body),
                   "successful move transfers capture")
        let directory = source.url.deletingLastPathComponent()
        let pending = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".note-") && $0.lastPathComponent.hasSuffix(".pending") }
        let originalCopy = pending.first { url in
            var current = stat()
            return stat(url.path, &current) == 0 && current.st_dev == originalStat.st_dev && current.st_ino == originalStat.st_ino
        }
        guard let originalCopy else { throw CheckFailure.failed("successful move retains original source inode") }
        try verify(try Data(contentsOf: originalCopy) == original, "retained original preserves exact source bytes")
        _ = try await service.moveCapture(id: id, from: target, to: laterTarget)
        var afterMove = stat()
        let retainedAfterMove = try Data(contentsOf: originalCopy)
        try verify(stat(originalCopy.path, &afterMove) == 0 && afterMove.st_dev == originalStat.st_dev &&
                   afterMove.st_ino == originalStat.st_ino && retainedAfterMove == original,
                   "later move leaves earlier retained original intact")
    }

    // Replacing the destination after validation must leave a discoverable recovery copy.
    for identical in [false, true] {
        let source = note(identical ? "Cleanup duplicate source" : "Cleanup source")
        let target = note(identical ? "Cleanup duplicate target" : "Cleanup target")
        let id = UUID()
        let body = identical ? "cleanup duplicate body" : "cleanup body"
        let reached = base.appendingPathComponent(identical ? "cleanup-duplicate-reached" : "cleanup-reached")
        try await save(id, body, to: source)
        var originalStat = stat()
        try verify(stat(source.url.path, &originalStat) == 0, "cleanup source identity is available")
        try checkWrite("# Cleanup target\n", to: target.url)
        let old = try Data(contentsOf: target.url)
        if identical { try await save(id, body, to: target) }
        await writer.setBeforeCaptureMoveCleanup { url in
            do {
                try old.write(to: url, options: .atomic)
                try Data("reached".utf8).write(to: reached)
            } catch {}
        }
        var message = ""
        var recoveryURL: URL?
        do {
            _ = try await service.moveCapture(id: id, from: source, to: target)
            throw CheckFailure.failed("destination replacement during cleanup must fail")
        } catch {
            if error is CheckFailure { throw error }
            message = error.localizedDescription
            recoveryURL = (error as NSError).userInfo[NSURLErrorKey] as? URL
        }
        await writer.setBeforeCaptureMoveCleanup(nil)
        try verify(FileManager.default.fileExists(atPath: reached.path), "cleanup replacement was performed")
        try verify(try Data(contentsOf: target.url) == old, "cleanup preserves replacement destination")
        let sourceStillHasBody = (try? checkRead(source.url).contains(body)) == true
        let recoveryFiles = try FileManager.default.contentsOfDirectory(at: source.url.deletingLastPathComponent(),
                                                                      includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".note-") && $0.lastPathComponent.hasSuffix(".pending") }
        let recovery = recoveryFiles.first { (try? String(contentsOf: $0, encoding: .utf8).contains(body)) == true }
        try verify(sourceStillHasBody || recovery != nil, "cleanup keeps the original capture recoverable")
        if !sourceStillHasBody, let recovery {
            try verify(message.contains(recovery.path) || message.contains(recovery.lastPathComponent),
                       "cleanup error identifies the retained recovery file")
        }
        guard let recoveryURL else { throw CheckFailure.failed("cleanup must identify the retained original") }
        var recoveryStat = stat()
        try verify(stat(recoveryURL.path, &recoveryStat) == 0 && recoveryStat.st_dev == originalStat.st_dev &&
                   recoveryStat.st_ino == originalStat.st_ino, "cleanup recovery is the original file")
        try verify(try String(contentsOf: recoveryURL, encoding: .utf8).contains(body), "cleanup recovery retains the capture")
    }

    for identical in [false, true] {
        let source = note(identical ? "Fallback duplicate/Source" : "Fallback/Source")
        let target = note(identical ? "Fallback duplicate target" : "Fallback target")
        let id = UUID()
        let body = identical ? "private duplicate fallback body" : "private fallback body"
        let reached = base.appendingPathComponent(identical ? "fallback-duplicate-reached" : "fallback-reached")
        try await save(id, body, to: source)
        let original = try Data(contentsOf: source.url)
        try checkWrite("# Fallback target\n", to: target.url)
        let oldTarget = try Data(contentsOf: target.url)
        if identical { try await save(id, body, to: target) }
        await writer.setCaptureMoveRecoveryFailure { url in
            do {
                let files = try FileManager.default.contentsOfDirectory(at: source.url.deletingLastPathComponent(),
                                                                        includingPropertiesForKeys: nil)
                guard let pending = files.first(where: { $0.lastPathComponent.hasPrefix(".note-") && $0.lastPathComponent.hasSuffix(".pending") }) else { return }
                try FileManager.default.removeItem(at: pending)
                try oldTarget.write(to: url, options: .atomic)
                try Data("reached".utf8).write(to: reached)
            } catch {}
        }
        do {
            _ = try await service.moveCapture(id: id, from: source, to: target)
            throw CheckFailure.failed("failed recovery write must not report success")
        } catch {
            if error is CheckFailure { throw error }
            let info = (error as NSError).userInfo
            try verify(info[NSURLErrorKey] == nil, "failed recovery write has no stale URL")
            guard let contents = info["FocusNotesRecoveryContents"] as? () -> Data else {
                throw CheckFailure.failed("failed recovery write exposes original bytes for recovery")
            }
            try verify(contents() == original, "recovery retains the exact original note")
            try verify(!error.localizedDescription.contains(body) && !String(describing: error).contains(body),
                       "recovery error does not disclose note contents")
        }
        await writer.setCaptureMoveRecoveryFailure(nil)
        try verify(FileManager.default.fileExists(atPath: reached.path), "post-cleanup replacement was performed")
        try verify(try Data(contentsOf: target.url) == oldTarget, "post-cleanup replacement survives")
    }

    // A recovery URL must resolve to the original, even if a pending path or parent changes.
    for scenario in ["missing", "replaced", "renamed-parent"] {
        let source = note("Recovery \(scenario)/Source"), target = note("Recovery target \(scenario)")
        let id = UUID(), body = "original recovery \(scenario)"
        let sourceDirectory = source.url.deletingLastPathComponent()
        let renamedDirectory = vault.root.appendingPathComponent("Recovery relocated \(scenario)")
        let backup = base.appendingPathComponent("recovery-backup-\(scenario)")
        let reached = base.appendingPathComponent("recovery-reached-\(scenario)")
        try await save(id, body, to: source)
        var originalStat = stat()
        try verify(stat(source.url.path, &originalStat) == 0, "\(scenario) original identity is available")
        try checkWrite("# Recovery target\n", to: target.url)
        let oldTarget = try Data(contentsOf: target.url)
        await writer.setBeforeCaptureMoveCleanup { url in
            do {
                let files = try FileManager.default.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil)
                guard let pending = files.first(where: { $0.lastPathComponent.hasPrefix(".note-") && $0.lastPathComponent.hasSuffix(".pending") }) else { return }
                if scenario == "renamed-parent" {
                    try FileManager.default.moveItem(at: sourceDirectory, to: renamedDirectory)
                } else {
                    try FileManager.default.moveItem(at: pending, to: backup)
                    if scenario == "replaced" {
                        try Data("unrelated replacement".utf8).write(to: pending)
                    }
                }
                try oldTarget.write(to: url, options: .atomic)
                try Data(pending.path.utf8).write(to: reached)
            } catch {}
        }
        var recoveryURL: URL?
        var errorMessage = ""
        do {
            _ = try await service.moveCapture(id: id, from: source, to: target)
            throw CheckFailure.failed("\(scenario) recovery must fail")
        } catch {
            if error is CheckFailure { throw error }
            recoveryURL = (error as NSError).userInfo[NSURLErrorKey] as? URL
            errorMessage = error.localizedDescription
        }
        await writer.setBeforeCaptureMoveCleanup(nil)
        try verify(FileManager.default.fileExists(atPath: reached.path), "\(scenario) recovery race was performed")
        try verify(try Data(contentsOf: target.url) == oldTarget, "\(scenario) preserves the destination edit")
        if let recoveryURL {
            let recovered = try? String(contentsOf: recoveryURL, encoding: .utf8)
            try verify(recovered?.contains(body) == true, "\(scenario) advertises only a recoverable original")
            var recoveryStat = stat()
            try verify(stat(recoveryURL.path, &recoveryStat) == 0 && recoveryStat.st_dev == originalStat.st_dev &&
                       recoveryStat.st_ino == originalStat.st_ino, "\(scenario) URL identifies the original file")
        } else {
            let oldPath = try String(contentsOf: reached, encoding: .utf8)
            try verify(!errorMessage.contains(oldPath), "\(scenario) does not advertise an invalid recovery path")
        }
        if scenario == "renamed-parent" {
            let files = try FileManager.default.contentsOfDirectory(at: renamedDirectory, includingPropertiesForKeys: nil)
            try verify(files.contains { (try? String(contentsOf: $0, encoding: .utf8).contains(body)) == true },
                       "renamed parent retains the original")
        } else {
            try verify(try String(contentsOf: backup, encoding: .utf8).contains(body), "\(scenario) retains the original")
            if scenario == "replaced" {
                let oldPath = try String(contentsOf: reached, encoding: .utf8)
                try verify(try String(contentsOfFile: oldPath, encoding: .utf8) == "unrelated replacement",
                           "replacement at the pending name is preserved")
            }
        }
    }

    let metadataSource = note("Metadata source"), metadataTarget = note("Metadata target")
    let metadataID = UUID()
    try await save(metadataID, "metadata body", to: metadataSource)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: metadataSource.url.path)
    let attribute = "com.focusnotes.check"
    let value = Data("retained tag".utf8)
    let setResult = metadataSource.url.path.withCString { path in
        attribute.withCString { name in value.withUnsafeBytes { setxattr(path, name, $0.baseAddress, value.count, 0, 0) } }
    }
    try verify(setResult == 0, "test extended attribute was set")
    _ = try await service.moveCapture(id: metadataID, from: metadataSource, to: metadataTarget)
    let mode = (try FileManager.default.attributesOfItem(atPath: metadataSource.url.path)[.posixPermissions] as? NSNumber)?.intValue
    try verify(mode == 0o640, "source permissions survive move")
    var copied = Data(count: value.count)
    let bytesRead = metadataSource.url.path.withCString { path in
        attribute.withCString { name in copied.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, value.count, 0, 0) } }
    }
    try verify(bytesRead == value.count && copied == value, "source extended attribute survives move")

    let readOnlySource = note("Read only source"), readOnlyTarget = note("Read only target")
    let readOnlyID = UUID()
    try await save(readOnlyID, "read only body", to: readOnlySource)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnlySource.url.path)
    do {
        _ = try await service.moveCapture(id: readOnlyID, from: readOnlySource, to: readOnlyTarget)
        throw CheckFailure.failed("read only source must not be changed")
    } catch {
        if error is CheckFailure { throw error }
    }
    try verify(try checkRead(readOnlySource.url).contains("read only body"), "read only source retains body")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: readOnlySource.url.path)

    let whitespaceSource = note("Whitespace source"), whitespaceTarget = note("Whitespace target")
    let whitespaceID = UUID()
    try await save(whitespaceID, "line one\nline two", to: whitespaceSource)
    try await save(whitespaceID, "line one\nline two", to: whitespaceTarget)
    try checkWrite(try checkRead(whitespaceSource.url).replacingOccurrences(of: "line one\n", with: "line one  \n"), to: whitespaceSource.url)
    do {
        _ = try await service.moveCapture(id: whitespaceID, from: whitespaceSource, to: whitespaceTarget)
        throw CheckFailure.failed("different hard break must conflict")
    } catch is CaptureMoveError {}
    let a = note("A"), b = note("B")
    let first = UUID(), second = UUID()
    try await save(first, "first body", to: a)
    try await save(second, "second body", to: a)
    let original = try checkRead(a.url)
    let markerLine = original.components(separatedBy: "\n").first { $0.hasPrefix("<!-- capture:") }!
    let moved = try await service.moveCapture(id: first, from: a, to: b)
    let remaining = try checkRead(a.url), target = try checkRead(b.url)
    try verify(moved.destination == b && moved.captureID == first, "move returns destination and identity")
    try verify(!remaining.contains(checkCaptureMarker(first)) && !remaining.contains("first body"), "source loses moved capture")
    try verify(target.contains(markerLine) && target.contains("first body") && target.contains("### Safari"), "destination preserves marker, body and heading")
    try verify(remaining.contains("### Safari") && remaining.contains("second body"), "first move retains shared source heading")

    // Moving a grouped second capture must leave its earlier heading untouched.
    let grouped = note("Grouped"), groupedTarget = note("Grouped target")
    let g1 = UUID(), g2 = UUID()
    try await save(g1, "group one", to: grouped)
    try await save(g2, "group two", to: grouped)
    _ = try await service.moveCapture(id: g2, from: grouped, to: groupedTarget)
    try verify(try checkRead(grouped.url).contains("### Safari"), "grouped capture never removes earlier heading")
    try verify(try checkRead(groupedTarget.url).contains("### Safari"), "grouped capture carries source heading")

    let image = try await service.saveImage(png: Data([1, 2, 3]), source: CaptureSource(appName: "Preview"), noteTitle: "Images")
    let imageText = try checkRead(image.destination.url)
    let imageLine = imageText.components(separatedBy: "\n").first { $0.hasPrefix("![](") }!
    let assetPath = String(imageLine.dropFirst(4).dropLast())
    let nested = note("Sessions/Nested")
    _ = try await service.moveCapture(id: image.captureID, from: image.destination, to: nested)
    let expectedCapture = Capture(id: image.captureID, createdAt: now, content: .image(assetPath: assetPath), source: CaptureSource(appName: "Preview"))
    let expectedImage = CaptureFormat.block(for: expectedCapture, noteRelativeDir: "Sessions", calendar: calendar)
        .components(separatedBy: "\n").first { $0.hasPrefix("![](") }!
    try verify(try checkRead(nested.url).contains(expectedImage), "moved image matches destination format")
    try verify(FileManager.default.fileExists(atPath: vault.root.appendingPathComponent(assetPath).path), "move leaves PNG in place")

    let links = note("Links"), linksTarget = note("Sessions/Links")
    let linksID = UUID()
    try await save(linksID, "![one](assets/a%20b.png) ![two](<assets/c d.png>) ![three](assets/a(b).png) ![web](https://example.com/a.png) ![absolute](/tmp/a.png)", to: links)
    _ = try await service.moveCapture(id: linksID, from: links, to: linksTarget)
    let rewrittenLinks = try checkRead(linksTarget.url)
    try verify(rewrittenLinks.contains("![one](../assets/a%20b.png)") && rewrittenLinks.contains("![two](<../assets/c%20d.png>)") && rewrittenLinks.contains("![three](../assets/a%28b%29.png)"), "all relative images are resolved and encoded")
    try verify(rewrittenLinks.contains("![web](https://example.com/a.png)") && rewrittenLinks.contains("![absolute](/tmp/a.png)"), "absolute and scheme links remain unchanged")

    let edited = note("Edited"), editedTarget = note("Edited target")
    let e1 = UUID(), e2 = UUID()
    try await save(e1, "original body", to: edited)
    var editedText = try checkRead(edited.url)
    editedText += "\nuser annotation\n<!-- thought:x -->\n\n"
    try checkWrite(editedText, to: edited.url)
    try await save(e2, "following capture", to: edited)
    try checkWrite(try checkRead(edited.url) + "\n## Stay here\nsection body\n", to: edited.url)
    _ = try await service.moveCapture(id: e1, from: edited, to: editedTarget)
    let editedRemaining = try checkRead(edited.url), editedMoved = try checkRead(editedTarget.url)
    try verify(editedMoved.contains("user annotation\n<!-- thought:x -->"), "unknown comments and annotations travel")
    try verify(!editedMoved.contains("following capture") && !editedMoved.contains("Stay here") && editedRemaining.contains("following capture") && editedRemaining.contains("section body"), "next capture and section remain")
    _ = try await service.moveCapture(id: e2, from: edited, to: editedTarget)
    try verify(try checkRead(edited.url).contains("## Stay here\nsection body"), "heading bounds stop the second block")
    try verify(!checkRead(edited.url).contains("\n\n\n"), "removal leaves no excess blank lines")

    // A note block between captures must not orphan the heading that later captures share.
    let gapSource = note("Heading gap"), gapTarget = note("Heading gap target")
    let gapA = UUID(), gapB = UUID(), gapNote = UUID()
    try checkWrite("### Safari\n\(checkCaptureMarker(gapA)) -->\ngap first\n\n<!-- note:\(gapNote.uuidString.lowercased()) -->\ngap note\n\n\(checkCaptureMarker(gapB)) -->\ngap second\n", to: gapSource.url)
    _ = try await service.moveCapture(id: gapA, from: gapSource, to: gapTarget)
    let gapRemaining = try checkRead(gapSource.url)
    try verify(gapRemaining.contains("### Safari") && gapRemaining.contains("gap note") && gapRemaining.contains("gap second"), "heading survives a note block before a later capture")
    try verify(!gapRemaining.contains("gap first") && !gapRemaining.contains(checkCaptureMarker(gapA)), "moved capture leaves the source")

    let aBytes = try Data(contentsOf: a.url), bBytes = try Data(contentsOf: b.url)
    do {
        _ = try await service.moveCapture(id: UUID(), from: a, to: b)
        throw CheckFailure.failed("unknown capture moved")
    } catch let error as CaptureMoveError {
        try verify(error == .notFound(noteTitle: a.title), "unknown identity reports notFound")
    }
    try verify(try Data(contentsOf: a.url) == aBytes && Data(contentsOf: b.url) == bBytes, "notFound changes neither note")
    _ = try await service.moveCapture(id: second, from: a, to: a)
    try verify(try Data(contentsOf: a.url) == aBytes, "same-note move writes nothing")

    let rollbackSource = note("Rollback source"), rollbackTarget = note("Rollback target")
    let rollbackID = UUID()
    try await save(rollbackID, "retain original", to: rollbackSource)
    let beforeRollback = try Data(contentsOf: rollbackSource.url)
    await writer.setBeforeCaptureMoveRemoval { _ in throw CocoaError(.fileWriteNoPermission) }
    do {
        _ = try await service.moveCapture(id: rollbackID, from: rollbackSource, to: rollbackTarget)
        throw CheckFailure.failed("injected removal failure succeeded")
    } catch let error as CaptureMoveError {
        try verify(error == .writeFailed(noteTitle: rollbackSource.title), "removal failure identifies source")
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try Data(contentsOf: rollbackSource.url) == beforeRollback, "failed removal retains byte-identical source")
    try verify(!FileManager.default.fileExists(atPath: rollbackTarget.url.path), "failed removal rolls destination back")

    // A real intervening edit must be detected without overwriting that edit.
    await writer.setBeforeCaptureMoveRemoval { url in
        let data = try Data(contentsOf: url)
        try (data + Data("external edit\n".utf8)).write(to: url)
    }
    do {
        _ = try await service.moveCapture(id: rollbackID, from: rollbackSource, to: rollbackTarget)
        throw CheckFailure.failed("changed source was overwritten")
    } catch let error as CaptureMoveError {
        try verify(error == .sourceChanged(noteTitle: rollbackSource.title), "intervening edit reports sourceChanged")
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try Data(contentsOf: rollbackSource.url) == beforeRollback + Data("external edit\n".utf8), "intervening edit survives")
    try verify(!FileManager.default.fileExists(atPath: rollbackTarget.url.path), "sourceChanged rolls destination back")

    // A path differing only in case names the same file on case-insensitive volumes.
    let aliasSource = note("inbox")
    let aliasTarget = Destination(url: vault.root.appendingPathComponent("Inbox.md"), title: "Inbox", kind: .note)
    let aliasID = UUID()
    try await save(aliasID, "alias body", to: aliasSource)
    let aliasBytes = try Data(contentsOf: aliasSource.url)
    if FileManager.default.fileExists(atPath: aliasTarget.url.path) {
        _ = try await service.moveCapture(id: aliasID, from: aliasSource, to: aliasTarget)
        try verify(try Data(contentsOf: aliasSource.url) == aliasBytes, "case alias of the source writes nothing")
    } else { print("Skipping case-alias move check: volume is case-sensitive.") }

    // A different destination copy must not cost the source its extra lines.
    let conflictSource = note("Conflict source"), conflictTarget = note("Conflict target")
    let conflictID = UUID()
    try await save(conflictID, "shared body", to: conflictSource)
    try await save(conflictID, "shared body", to: conflictTarget)
    try checkWrite(try checkRead(conflictSource.url) + "my thought\n", to: conflictSource.url)
    let conflictSourceBytes = try Data(contentsOf: conflictSource.url), conflictTargetBytes = try Data(contentsOf: conflictTarget.url)
    do {
        _ = try await service.moveCapture(id: conflictID, from: conflictSource, to: conflictTarget)
        throw CheckFailure.failed("divergent destination copy accepted")
    } catch let error as CaptureMoveError {
        try verify(error == .conflict(noteTitle: conflictTarget.title), "divergent destination copy reports conflict")
    }
    try verify(try Data(contentsOf: conflictSource.url) == conflictSourceBytes && Data(contentsOf: conflictTarget.url) == conflictTargetBytes, "conflict changes neither note")

    // An identical destination copy completes an interrupted move.
    let resumeSource = note("Resume source"), resumeTarget = note("Resume target")
    let resumeID = UUID()
    try await save(resumeID, "resume body", to: resumeSource)
    try await save(resumeID, "resume body", to: resumeTarget)
    _ = try await service.moveCapture(id: resumeID, from: resumeSource, to: resumeTarget)
    try verify(try !checkRead(resumeSource.url).contains(checkCaptureMarker(resumeID)), "identical copy removes the source block")
    try verify(try checkRead(resumeTarget.url).components(separatedBy: checkCaptureMarker(resumeID)).count == 2, "identical copy is kept once")

    // A non-cooperating append before the receipt must survive rollback.
    let receiptSource = note("Receipt source"), receiptTarget = note("Receipt target")
    let receiptID = UUID()
    let receiptReached = base.appendingPathComponent("receipt-removal-reached")
    try await save(receiptID, "receipt body", to: receiptSource)
    try checkWrite("# Receipt target\n", to: receiptTarget.url)
    await writer.setBeforeCaptureMoveReceipt { url in
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("\n<!-- note:00000000-0000-0000-0000-000000000001 -->\nexternal receipt edit\n".utf8))
    }
    await writer.setBeforeCaptureMoveRemoval { _ in
        try Data("reached".utf8).write(to: receiptReached)
        throw CocoaError(.fileWriteNoPermission)
    }
    do {
        _ = try await service.moveCapture(id: receiptID, from: receiptSource, to: receiptTarget)
        throw CheckFailure.failed("forced failure succeeded")
    } catch {
        if error is CheckFailure { throw error }
    }
    await writer.setBeforeCaptureMoveReceipt(nil)
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(FileManager.default.fileExists(atPath: receiptReached.path), "receipt test reached source removal")
    try verify(try checkRead(receiptSource.url).contains("receipt body"), "receipt failure retains source")
    try verify(try checkRead(receiptTarget.url).contains("external receipt edit"), "receipt failure retains external edit")

    // Rollback never touches a destination edited after our append.
    let editSource = note("Edit source"), editTarget = note("Edit target")
    let editID = UUID()
    try await save(editID, "edit body", to: editSource)
    try checkWrite("# Edit target\n\nexisting\n", to: editTarget.url)
    let editSourceBytes = try Data(contentsOf: editSource.url)
    let editTargetURL = editTarget.url
    await writer.setBeforeCaptureMoveRemoval { _ in
        try (Data(contentsOf: editTargetURL) + Data("edited meanwhile\n".utf8)).write(to: editTargetURL)
        throw CocoaError(.fileWriteNoPermission)
    }
    do {
        _ = try await service.moveCapture(id: editID, from: editSource, to: editTarget)
        throw CheckFailure.failed("injected removal failure succeeded")
    } catch {
        if error is CheckFailure { throw error }
        try verify(error.localizedDescription.contains("Check both notes"), "partial failure identifies retained copy")
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try checkRead(editTarget.url).contains("edited meanwhile"), "rollback keeps intervening destination edit")
    try verify(try Data(contentsOf: editSource.url) == editSourceBytes, "rollback after destination edit retains source")

    // A writer can change the destination after the rollback identity check.
    for created in [false, true] {
        let source = note(created ? "Rollback replacement source" : "Rollback append source")
        let target = note(created ? "Rollback replacement target" : "Rollback append target")
        let id = UUID()
        let body = created ? "replacement rollback body" : "append rollback body"
        let external = created ? "replacement from editor\n" : "external rollback append\n"
        let reached = base.appendingPathComponent(created ? "rollback-replace-reached" : "rollback-append-reached")
        try await save(id, body, to: source)
        if !created { try checkWrite("# Existing target\n", to: target.url) }
        await writer.setBeforeCaptureMoveRemoval { _ in throw CocoaError(.fileWriteNoPermission) }
        await writer.setBeforeCaptureMoveRollback { url in
            do {
                if created {
                    try Data(external.utf8).write(to: url, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    _ = try handle.seekToEnd()
                    try handle.write(contentsOf: Data(external.utf8))
                }
                try Data("reached".utf8).write(to: reached)
            } catch {}
        }
        do {
            _ = try await service.moveCapture(id: id, from: source, to: target)
            throw CheckFailure.failed("rollback race must fail")
        } catch {
            if error is CheckFailure { throw error }
            try verify(error.localizedDescription.contains("Check both notes"), "rollback race reports partial outcome")
        }
        await writer.setBeforeCaptureMoveRemoval(nil)
        await writer.setBeforeCaptureMoveRollback(nil)
        try verify(FileManager.default.fileExists(atPath: reached.path), "rollback race edit was performed")
        try verify(try checkRead(target.url).contains(external), "rollback preserves concurrent destination content")
        try verify(try checkRead(source.url).contains(body), "rollback race retains original capture")
    }

    // Rollback restores the destination's exact bytes, or removes a note the move created.
    let exactSource = note("Exact source"), exactTarget = note("Exact target"), createdTarget = note("Created target")
    let exactID = UUID()
    try await save(exactID, "exact body", to: exactSource)
    try checkWrite("# Exact target\n\n### Safari", to: exactTarget.url)
    let exactTargetBytes = try Data(contentsOf: exactTarget.url)
    await writer.setBeforeCaptureMoveRemoval { _ in throw CocoaError(.fileWriteNoPermission) }
    for target in [exactTarget, createdTarget] {
        do {
            _ = try await service.moveCapture(id: exactID, from: exactSource, to: target)
            throw CheckFailure.failed("injected removal failure succeeded")
        } catch is CaptureMoveError {}
    }
    await writer.setBeforeCaptureMoveRemoval(nil)
    try verify(try Data(contentsOf: exactTarget.url) == exactTargetBytes, "rollback restores exact destination bytes")
    try verify(!FileManager.default.fileExists(atPath: createdTarget.url.path), "rollback removes a destination the move created")

    // An editor's atomic save just before the source swap survives, and the move fails.
    let swapSource = note("Swap source"), swapTarget = note("Swap target")
    let swapID = UUID()
    try await save(swapID, "swap body", to: swapSource)
    try checkWrite("# Swap target\n\nexisting\n", to: swapTarget.url)
    let swapTargetBytes = try Data(contentsOf: swapTarget.url)
    await writer.setBeforeCaptureMoveSwap { url in
        let staged = url.deletingLastPathComponent().appendingPathComponent("editor-save.tmp")
        try Data("editor version\n".utf8).write(to: staged)
        guard rename(staged.path, url.path) == 0 else { throw POSIXError(.EIO) }
    }
    do {
        _ = try await service.moveCapture(id: swapID, from: swapSource, to: swapTarget)
        throw CheckFailure.failed("swap over an editor save succeeded")
    } catch let error as CaptureMoveError {
        try verify(error == .sourceChanged(noteTitle: swapSource.title), "replacement before swap reports sourceChanged")
    }
    await writer.setBeforeCaptureMoveSwap(nil)
    try verify(try checkRead(swapSource.url) == "editor version\n", "editor save stays at the source path")
    try verify(try Data(contentsOf: swapTarget.url) == swapTargetBytes, "replacement before swap rolls destination back")

    let invalidSource = note("Typed marker")
    let typedID = UUID()
    try checkWrite("# Typed\n<!-- note:\(typedID.uuidString.lowercased()) -->\nbody\n", to: invalidSource.url)
    let typedBytes = try Data(contentsOf: invalidSource.url)
    do {
        _ = try await service.moveCapture(id: typedID, from: invalidSource, to: b)
        throw CheckFailure.failed("typed note marker was moved")
    } catch let error as CaptureMoveError {
        try verify(error == .notFound(noteTitle: invalidSource.title), "typed marker is not a plain capture")
    }
    try verify(try Data(contentsOf: invalidSource.url) == typedBytes, "typed marker remains untouched")

    let blocked = note("Blocked")
    try FileManager.default.createDirectory(at: blocked.url, withIntermediateDirectories: true)
    let beforeBlocked = try Data(contentsOf: a.url)
    do {
        _ = try await service.moveCapture(id: second, from: a, to: blocked)
        throw CheckFailure.failed("directory destination accepted")
    } catch let error as CaptureMoveError {
        try verify(error == .writeFailed(noteTitle: blocked.title), "append failure identifies destination")
    }
    try verify(try Data(contentsOf: a.url) == beforeBlocked, "append failure retains source bytes")

    let sectionNote = note("Sections")
    try checkWrite("# Sections\n\n## First\n```swift\n## Ignored\n```\n## Last\n~~~\n## Also ignored\n~~~\n", to: sectionNote.url)
    let section = try await service.section(of: sectionNote)
    try verify(section == "Last", "section returns last heading outside fences")
    let saved = try await service.save(PreparedCapture(capture: Capture(id: UUID(), createdAt: now, content: .text("section capture"), source: CaptureSource()), destination: sectionNote))
    try verify(saved.section == "Last", "save includes destination section")
    let noSection = try await service.section(of: b)
    let missingSection = try await service.section(of: note("Missing"))
    try verify(noSection == nil && missingSection == nil, "no heading and missing file return nil")
    try checkWrite("## Outside\n````swift\n```\n## Hidden\n````\n", to: sectionNote.url)
    let longFenceSection = try await service.section(of: sectionNote)
    try verify(longFenceSection == "Outside", "shorter fences do not close a longer code fence")
    print("Capture move and section checks passed.")
}
