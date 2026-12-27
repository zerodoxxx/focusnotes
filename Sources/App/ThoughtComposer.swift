import Core
import Foundation
import os

/// Drafts and saves for per-capture thoughts. Every call is keyed by the capture the editor opened for.
@MainActor
final class ThoughtComposer {
    typealias Write = (_ text: String, _ captureID: UUID, _ note: URL) async throws -> Void
    typealias Destination = () async throws -> URL

    struct Identity: Hashable {
        let captureID: UUID
        let reviewPath: String?
    }

    enum SaveOutcome: Equatable { case saved, failed(String) }
    static let saveFailedMessage = "Couldn't save your thought. Your text is kept."
    static let captureMissingMessage = "Couldn't find that capture in its note. Your text is kept."

    private let write: Write
    private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "thoughts")
    private var draftsByIdentity: [Identity: String] = [:]
    var drafts: [UUID: String] {
        Dictionary(uniqueKeysWithValues: draftsByIdentity.compactMap { key, value in
            key.reviewPath == nil ? (key.captureID, value) : nil
        })
    }
    private var savedThoughts: [Identity: String] = [:]
    private var destinations: [Identity: (resolve: Destination, write: Write)] = [:]
    private var pendingSaves: [Identity: [UUID: String]] = [:]

    init(write: @escaping Write) { self.write = write }

    /// The index is consulted first so a failed commit cannot block saving to a capture the index already places.
    static func resolveNote(indexed: () async -> URL?, known: () async throws -> URL) async throws -> URL {
        if let url = await indexed() { return url }
        return try await known()
    }

    /// The unscoped identity follows the index for search and toast editors.
    func begin(_ captureID: UUID, savedThought: String?, savedStateLoaded: Bool = false,
               write: Write? = nil, destination: @escaping Destination) -> String {
        begin(Identity(captureID: captureID, reviewPath: nil), savedThought: savedThought,
              savedStateLoaded: savedStateLoaded, write: write, destination: destination)
    }

    func begin(_ identity: Identity, savedThought: String?, savedStateLoaded: Bool = false,
               write: Write? = nil, destination: @escaping Destination) -> String {
        if savedStateLoaded || savedThought != nil { savedThoughts[identity] = savedThought }
        destinations[identity] = (destination, write ?? self.write)
        return draftsByIdentity[identity] ?? savedThoughts[identity] ?? ""
    }

    func close(_ captureID: UUID, text: String) {
        close(Identity(captureID: captureID, reviewPath: nil), text: text)
    }

    func close(_ identity: Identity, text: String) {
        let pendingChangesText = pendingSaves[identity]?.values.contains { $0 != text } ?? false
        if text == savedThoughts[identity] ?? "", !pendingChangesText { draftsByIdentity[identity] = nil } else { draftsByIdentity[identity] = text }
    }

    func save(_ captureID: UUID, text: String) async -> SaveOutcome {
        await save(Identity(captureID: captureID, reviewPath: nil), text: text)
    }

    func save(_ identity: Identity, text: String) async -> SaveOutcome {
        draftsByIdentity[identity] = text
        let saveID = UUID()
        pendingSaves[identity, default: [:]][saveID] = text
        defer {
            pendingSaves[identity]?[saveID] = nil
            if pendingSaves[identity]?.isEmpty == true { pendingSaves[identity] = nil }
            if let draft = draftsByIdentity[identity], draft == savedThoughts[identity] ?? "",
               !(pendingSaves[identity]?.values.contains { $0 != draft } ?? false) {
                draftsByIdentity[identity] = nil
            }
        }
        do {
            guard let destination = destinations[identity] else { throw ThoughtWriteError.captureNotFound }
            try await destination.write(text, identity.captureID, try await destination.resolve())
            if draftsByIdentity[identity] == text,
               !(pendingSaves[identity]?.contains { $0.key != saveID && $0.value != text } ?? false) {
                draftsByIdentity[identity] = nil
            }
            savedThoughts[identity] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            return .saved
        } catch {
            logger.error("Couldn't save thought (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            // Leave any newer draft written via close() while the save was in flight intact.
            return .failed(error as? ThoughtWriteError == .captureNotFound ? Self.captureMissingMessage : Self.saveFailedMessage)
        }
    }
}
