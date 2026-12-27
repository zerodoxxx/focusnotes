import Core
import Foundation
import os

/// Drafts and saves for per-capture thoughts. Every call is keyed by the capture the editor opened for.
@MainActor
final class ThoughtComposer {
    typealias Write = (_ text: String, _ captureID: UUID, _ note: URL) async throws -> Void
    typealias Destination = () async throws -> URL

    enum SaveOutcome: Equatable { case saved, failed(String) }
    static let saveFailedMessage = "Couldn't save your thought. Your text is kept."
    static let captureMissingMessage = "Couldn't find that capture in its note. Your text is kept."

    private let write: Write
    private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "thoughts")
    private(set) var drafts: [UUID: String] = [:]
    private var savedThoughts: [UUID: String] = [:]
    private var destinations: [UUID: (resolve: Destination, write: Write)] = [:]
    private var pendingSaves: [UUID: [UUID: String]] = [:]

    init(write: @escaping Write) { self.write = write }

    /// The index is consulted first so a failed commit cannot block saving to a capture the index already places.
    static func resolveNote(indexed: () async -> URL?, known: () async throws -> URL) async throws -> URL {
        if let url = await indexed() { return url }
        return try await known()
    }

    /// Binds the capture to its note and returns the editor text: draft, else saved thought, else empty.
    func begin(_ captureID: UUID, savedThought: String?, savedStateLoaded: Bool = false,
               write: Write? = nil, destination: @escaping Destination) -> String {
        if savedStateLoaded || savedThought != nil { savedThoughts[captureID] = savedThought }
        destinations[captureID] = (destination, write ?? self.write)
        return drafts[captureID] ?? savedThoughts[captureID] ?? ""
    }

    func close(_ captureID: UUID, text: String) {
        let pendingChangesText = pendingSaves[captureID]?.values.contains { $0 != text } ?? false
        if text == savedThoughts[captureID] ?? "", !pendingChangesText { drafts[captureID] = nil } else { drafts[captureID] = text }
    }

    func save(_ captureID: UUID, text: String) async -> SaveOutcome {
        drafts[captureID] = text
        let saveID = UUID()
        pendingSaves[captureID, default: [:]][saveID] = text
        defer {
            pendingSaves[captureID]?[saveID] = nil
            if pendingSaves[captureID]?.isEmpty == true { pendingSaves[captureID] = nil }
            if let draft = drafts[captureID], draft == savedThoughts[captureID] ?? "",
               !(pendingSaves[captureID]?.values.contains { $0 != draft } ?? false) {
                drafts[captureID] = nil
            }
        }
        do {
            guard let destination = destinations[captureID] else { throw ThoughtWriteError.captureNotFound }
            try await destination.write(text, captureID, try await destination.resolve())
            if drafts[captureID] == text,
               !(pendingSaves[captureID]?.contains { $0.key != saveID && $0.value != text } ?? false) {
                drafts[captureID] = nil
            }
            savedThoughts[captureID] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            return .saved
        } catch {
            logger.error("Couldn't save thought (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            // Leave any newer draft written via close() while the save was in flight intact.
            return .failed(error as? ThoughtWriteError == .captureNotFound ? Self.captureMissingMessage : Self.saveFailedMessage)
        }
    }
}
