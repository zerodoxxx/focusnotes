import Darwin
import Foundation
import os

/// O_APPEND protects capture writes. Session renames replace a complete snapshot atomically.
enum NoteFile {
    private static let attempts = 4
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev", category: "NoteFile")

    struct ManagedDirectoryEntry: Sendable {
        let name: String
        let isDirectory: Bool
        let noteSnapshot: VaultFileSnapshot?
        /// The note changed while its metadata was read; callers keep any prior state.
        let noteIsChanging: Bool
    }

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
        }
    }

    /// Keeps every directory descriptor in the path open so writes stay anchored
    /// even if a path component is replaced while the operation is in progress.
    private final class DirectoryChain: Sendable {
        let descriptors: [Int32]
        let names: [String?]
        let identities: [FileIdentity]

        init(descriptors: [Int32], names: [String?], identities: [FileIdentity]) {
            self.descriptors = descriptors
            self.names = names
            self.identities = identities
        }

        deinit {
            for descriptor in descriptors.reversed() { close(descriptor) }
        }

        var descriptor: Int32 { descriptors[descriptors.count - 1] }
    }

    private struct FileLocation: Sendable {
        let directories: DirectoryChain
        let name: String

        var parentDescriptor: Int32 { directories.descriptor }
    }

    /// Creates the app-managed folders through directory descriptors. The
    /// root anchor follows any selected-root symlink when it opens the root;
    /// links beneath that root are rejected.
    static func prepareManagedDirectory(_ relativePath: String, in root: VaultDirectoryAnchor) throws {
        _ = try openDirectory(root: root, components: pathComponents(relativePath), create: true)
    }

    static func listManagedDirectoryNames(in root: VaultDirectoryAnchor, relativePath: String) throws -> [String] {
        let components = relativePath.isEmpty ? [] : try pathComponents(relativePath)
        let directories = try openDirectory(root: root, components: components, create: false)
        // openat(".") creates an independent open-file description, so readdir
        // does not advance the retained root or directory descriptor offsets.
        let descriptor = openat(directories.descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw posixError()
        }
        defer { closedir(stream) }

        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                break
            }
            var value = entry.pointee
            let capacity = MemoryLayout.size(ofValue: value.d_name)
            let name = withUnsafePointer(to: &value.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        guard try isCurrent(directories) else { throw POSIXError(.EAGAIN) }
        return names
    }

    /// Lists names and classifies directories from the same validated descriptor.
    /// Known `d_type` values avoid opening every regular note as a candidate
    /// directory; unknown values fall back to descriptor-relative `fstatat`.
    /// When requested, eligible Markdown leaves also carry a no-follow metadata
    /// snapshot so callers can skip reopening unchanged files one at a time.
    static func listManagedDirectoryEntries(in root: VaultDirectoryAnchor,
                                            relativePath: String,
                                            includeNoteMetadata: Bool = false) throws -> [ManagedDirectoryEntry] {
        let components = relativePath.isEmpty ? [] : try pathComponents(relativePath)
        let directories = try openDirectory(root: root, components: components, create: false)
        let descriptor = openat(directories.descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw posixError()
        }
        defer { closedir(stream) }

        var entries: [ManagedDirectoryEntry] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                break
            }
            var value = entry.pointee
            let capacity = MemoryLayout.size(ofValue: value.d_name)
            let name = withUnsafePointer(to: &value.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }

            let isDirectory: Bool
            if value.d_type == DT_DIR {
                isDirectory = true
            } else if value.d_type == DT_UNKNOWN {
                var attributes = stat()
                guard fstatat(directories.descriptor, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw posixError()
                }
                isDirectory = attributes.st_mode & S_IFMT == S_IFDIR
            } else {
                isDirectory = false
            }

            var noteSnapshot: VaultFileSnapshot? = nil
            var noteIsChanging = false
            if includeNoteMetadata, !isDirectory, !name.hasPrefix("."),
               !name.hasPrefix("~$"), Vault.isNoteFile(atPath: name) {
                do {
                    noteSnapshot = try managedNoteMetadata(in: directories.descriptor, name: name)
                } catch let error as POSIXError where error.code == .EAGAIN {
                    noteIsChanging = true
                }
            }
            entries.append(ManagedDirectoryEntry(name: name, isDirectory: isDirectory,
                                                 noteSnapshot: noteSnapshot, noteIsChanging: noteIsChanging))
        }
        guard try isCurrent(directories) else { throw POSIXError(.EAGAIN) }
        return entries
    }

    private static func managedNoteMetadata(in parent: Int32, name: String) throws -> VaultFileSnapshot? {
        let descriptor = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if isAbsentErrno(errno) {
                return nil
            }
            throw posixError()
        }
        defer { close(descriptor) }

        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw posixError() }
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid() else { return nil }
        // Unlinked between openat and fstat: the note is changing, not foreign.
        if opened.st_nlink == 0 { throw POSIXError(.EAGAIN) }
        guard opened.st_nlink == 1 else { return nil }

        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            if isAbsentErrno(errno) {
                return nil
            }
            throw posixError()
        }
        guard current.st_mode & S_IFMT == S_IFREG,
              current.st_uid == getuid(), current.st_nlink == 1,
              FileIdentity(opened) == FileIdentity(current) else {
            throw POSIXError(.EAGAIN)
        }
        guard opened.st_size == current.st_size,
              opened.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec,
              opened.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec,
              opened.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
              opened.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec else {
            throw POSIXError(.EAGAIN)
        }
        return VaultFileSnapshot(contents: nil, attributes: opened)
    }

    /// Reads only a bounded prefix from a regular, app-owned, single-link note.
    /// O_NONBLOCK makes an attacker-created FIFO fail the type check without
    /// hanging note enumeration.
    /// A note replaced or unlinked mid-read (an editor's atomic save) is read again from the
    /// current path instead of reading as absent. Throws EAGAIN if it keeps changing.
    static func readManagedPrefix(_ count: Int, in root: VaultDirectoryAnchor, relativePath: String) throws -> Data? {
        for attempt in 1...attempts {
            do {
                return try readManagedPrefixOnce(count, in: root, relativePath: relativePath)
            } catch let error as POSIXError where error.code == .EAGAIN && attempt < attempts {
                continue
            }
        }
        throw POSIXError(.EAGAIN)
    }

    private static func readManagedPrefixOnce(_ count: Int, in root: VaultDirectoryAnchor, relativePath: String) throws -> Data? {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard try isCurrent(location.directories) else { return nil }
        let descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(descriptor) }
        _ = try validateManagedFile(descriptor, at: location)
        guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try reader.read(upToCount: count) ?? Data()
        guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
        _ = try validateManagedFile(descriptor, at: location)
        return data
    }

    static func readManagedSnapshot(in root: VaultDirectoryAnchor, relativePath: String,
                                    includingContents: Bool) throws -> VaultFileSnapshot? {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard try isCurrent(location.directories) else { return nil }
        let descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(descriptor) }
        let initialAttributes = try validateManagedFile(descriptor, at: location)
        guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
        let initial = try fingerprint(descriptor)
        let contents = includingContents ? try readAll(descriptor) : nil
        let finalAttributes = try validateManagedFile(descriptor, at: location)
        guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == initial,
              FileIdentity(initialAttributes) == FileIdentity(finalAttributes) else { throw POSIXError(.EAGAIN) }
        return VaultFileSnapshot(contents: contents, attributes: finalAttributes)
    }

    private static func pathComponents(_ path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw POSIXError(.EPERM)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, components.allSatisfy({ NoteTitle.isNamedComponent($0) }) else {
            throw POSIXError(.EPERM)
        }
        return components
    }

    private static func openDirectory(root: VaultDirectoryAnchor, components: [String], create: Bool) throws -> DirectoryChain {
        var descriptors = [try root.duplicateRoot(createIfMissing: create)]
        var names: [String?] = [nil]
        var identities: [FileIdentity] = []
        var rootAttributes = stat()
        guard fstat(descriptors[0], &rootAttributes) == 0 else { close(descriptors[0]); throw posixError() }
        guard rootAttributes.st_mode & S_IFMT == S_IFDIR, rootAttributes.st_uid == getuid() else {
            close(descriptors[0])
            throw POSIXError(.EPERM)
        }
        identities.append(FileIdentity(rootAttributes))
        do {
            for component in components {
                var next = openat(descriptors[descriptors.count - 1], component,
                                  O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, create {
                    if mkdirat(descriptors[descriptors.count - 1], component, 0o700) != 0, errno != EEXIST {
                        throw posixError()
                    }
                    next = openat(descriptors[descriptors.count - 1], component,
                                  O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else {
                    throw posixError()
                }
                var attributes = stat()
                guard fstat(next, &attributes) == 0 else { close(next); throw posixError() }
                guard attributes.st_mode & S_IFMT == S_IFDIR else { close(next); throw POSIXError(.ENOTDIR) }
                descriptors.append(next)
                names.append(component)
                identities.append(FileIdentity(attributes))
            }

            for descriptor in descriptors.dropFirst() {
                var attributes = stat()
                guard fstat(descriptor, &attributes) == 0 else { throw posixError() }
                guard attributes.st_uid == getuid() else { throw POSIXError(.EPERM) }
            }
            let chain = DirectoryChain(descriptors: descriptors, names: names, identities: identities)
            descriptors.removeAll()
            guard try isCurrent(chain) else { throw POSIXError(.EAGAIN) }
            return chain
        } catch {
            for descriptor in descriptors.reversed() { close(descriptor) }
            throw error
        }
    }

    private static func openLocation(root: VaultDirectoryAnchor, relativePath: String, createDirectories: Bool = false) throws -> FileLocation {
        let components = try pathComponents(relativePath)
        let directoryComponents = Array(components.dropLast())
        let directories = try openDirectory(root: root, components: directoryComponents, create: createDirectories)
        return FileLocation(directories: directories, name: components[components.count - 1])
    }

    private static func isCurrent(_ directories: DirectoryChain) throws -> Bool {
        guard directories.descriptors.count == directories.names.count,
              directories.descriptors.count == directories.identities.count else { return false }
        for index in directories.descriptors.indices {
            var opened = stat()
            guard fstat(directories.descriptors[index], &opened) == 0 else { throw posixError() }
            guard FileIdentity(opened) == directories.identities[index] else { return false }
            if index == 0 { continue }
            guard let name = directories.names[index] else { return false }
            var current = stat()
            guard fstatat(directories.descriptors[index - 1], name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return false }
                throw posixError()
            }
            guard current.st_mode & S_IFMT == S_IFDIR, FileIdentity(current) == directories.identities[index] else { return false }
        }
        return true
    }

    private static func isCurrent(_ descriptor: Int32, at location: FileLocation) throws -> Bool {
        guard try isCurrent(location.directories) else { return false }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw posixError() }
        var current = stat()
        guard fstatat(location.parentDescriptor, location.name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw posixError()
        }
        return current.st_mode & S_IFMT == S_IFREG && FileIdentity(opened) == FileIdentity(current)
    }

    private static func validateManagedFile(_ descriptor: Int32) throws -> stat {
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw posixError() }
        guard attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_uid == getuid(), attributes.st_nlink == 1 else { throw POSIXError(.EPERM) }
        return attributes
    }

    /// True for a regular, app-owned inode that is no longer the file at `location`. Whatever its
    /// link count (nlink 0 after an unlink, or a stale link), it is treated as replaced, not foreign.
    private static func isReplacedManagedFile(_ descriptor: Int32, at location: FileLocation) throws -> Bool {
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw posixError() }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_uid == getuid() else { return false }
        return try !isCurrent(descriptor, at: location)
    }

    /// A note replaced or unlinked mid-read reports EAGAIN; genuine ownership, type or link problems stay EPERM.
    private static func validateManagedFile(_ descriptor: Int32, at location: FileLocation) throws -> stat {
        do {
            return try validateManagedFile(descriptor)
        } catch let error as POSIXError where error.code == .EPERM {
            guard try isReplacedManagedFile(descriptor, at: location) else { throw error }
            throw POSIXError(.EAGAIN)
        }
    }

    /// Inbox is app-managed: migrate legacy broad modes without following a
    /// symlink or changing a hard-linked file outside the vault.
    static func prepareInbox(_ data: Data, in root: VaultDirectoryAnchor) throws {
        let location = try openLocation(root: root, relativePath: Vault.inboxFileName)
        guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
        var created = true
        var descriptor = openat(location.parentDescriptor, location.name,
                                O_RDWR | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor < 0, errno == EEXIST {
            created = false
            descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw posixError() }
        try withLockedDescriptor(descriptor) {
            // A creator whose header write failed may have removed the file while we waited.
            let attributes = try validateManagedFile(descriptor, at: location)
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
            let privateMode = attributes.st_mode & 0o700
            if attributes.st_mode & 0o7777 != privateMode {
                guard fchmod(descriptor, privateMode) == 0 else { throw posixError() }
            }
            // A capture that took the lock first has already written the header.
            if created, attributes.st_size == 0 {
                _ = try validateManagedFile(descriptor)
                guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
                try writeNewFile(data, to: descriptor, at: location)
            }
            // The directory descriptor anchors both open operations. A rename or
            // replacement during preparation must not be reported as success.
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
        }
    }

    /// Advisory state owned by the serial NoteWriter actor, never shared between
    /// writers. Every lookup still occurs under the inode's append lock.
    struct AppendCache {
        private var entries: [String: AppendState] = [:]
        private var order: [String] = []
        private(set) var fullScans = 0
        static let fileLimit = 8
        static let markerLimit = 50_000
        static let sourceByteLimit = 65_536

        var fileCount: Int { entries.count }

        mutating func take(_ path: String, matching fingerprint: Fingerprint) -> AppendState? {
            order.removeAll { $0 == path }
            guard let state = entries.removeValue(forKey: path), state.fingerprint == fingerprint else { return nil }
            return state
        }

        mutating func recordScan() { fullScans += 1 }

        mutating func store(_ state: AppendState, at path: String) {
            guard state.markerCount <= Self.markerLimit,
                  state.source.retainedByteCount <= Self.sourceByteLimit else { return }
            while order.count >= Self.fileLimit { entries.removeValue(forKey: order.removeFirst()) }
            while entries.values.reduce(state.markerCount, { $0 + $1.markerCount }) > Self.markerLimit,
                  !order.isEmpty { entries.removeValue(forKey: order.removeFirst()) }
            entries[path] = state
            order.append(path)
        }
    }

    struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: timespec
        let changed: timespec

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size &&
                lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
                lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }

    struct AppendState {
        var fingerprint: Fingerprint
        var markers: [String: [UInt64]] = [:]
        var markerCount = 0
        var source = NoteParser.SourceHeadingState()

        mutating func consume(_ data: Data, at offset: UInt64, calendar: Calendar) {
            // UUID prefixes also locate legacy markers and interrupted metadata.
            // A candidate is only accepted after its entire requested block is read.
            for prefix in [CaptureFormat.markerPrefix, CaptureFormat.noteMarkerPrefix, CaptureFormat.subheadingMarkerPrefix] {
                let needle = Data(prefix.utf8)
                var start = data.startIndex
                while start < data.endIndex,
                      let range = data.range(of: needle, in: start..<data.endIndex) {
                    let end = range.upperBound + CaptureFormat.uuidLength
                    if end <= data.endIndex {
                        let identity = String(decoding: data[range.lowerBound..<end], as: UTF8.self)
                        if UUID(uuidString: String(identity.suffix(CaptureFormat.uuidLength))) != nil {
                            markers[identity, default: []].append(offset + UInt64(range.lowerBound))
                            markerCount += 1
                            if markerCount > AppendCache.markerLimit { break }
                        }
                    }
                    start = range.upperBound
                }
            }
            source.consume(String(decoding: data, as: UTF8.self), calendar: calendar)
        }
    }

    static func create(_ data: Data, in root: VaultDirectoryAnchor, relativePath: String, requireNew: Bool = false) throws {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
        var descriptor = openat(location.parentDescriptor, location.name,
                                O_RDWR | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor < 0, errno == EEXIST, !requireNew {
            descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw posixError() }
            try withLockedDescriptor(descriptor) {
                // A creator whose header write failed may have removed the file while we waited.
                _ = try validateManagedFile(descriptor, at: location)
                guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
            }
            return
        }
        guard descriptor >= 0 else { throw posixError() }
        try withLockedDescriptor(descriptor) {
            let attributes = try validateManagedFile(descriptor)
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
            if attributes.st_size == 0 {
                _ = try validateManagedFile(descriptor)
                guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
                try writeNewFile(data, to: descriptor, at: location)
            }
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
        }
    }

    struct MoveSnapshot {
        let contents: Data
        let fingerprint: Fingerprint
    }

    struct MoveRecoveryRequired: Error, CustomStringConvertible {
        let name: String?
        let validate: (@Sendable (URL) -> Bool)?
        let contents: @Sendable () -> Data

        init(name: String?, validate: (@Sendable (URL) -> Bool)? = nil, contents: @escaping @Sendable () -> Data) {
            self.name = name
            self.validate = validate
            self.contents = contents
        }

        var description: String { "Move recovery required" }
    }

    private static func recoveryRequired(at location: FileLocation, descriptor: Int32,
                                         expected: Data) -> MoveRecoveryRequired {
        guard let identity = try? fingerprint(descriptor),
              (try? isCurrent(descriptor, at: location)) == true,
              (try? readAll(descriptor)) == expected else {
            return MoveRecoveryRequired(name: nil, contents: { expected })
        }
        let device = identity.device
        let inode = identity.inode
        let validate: @Sendable (URL) -> Bool = { url in
            guard url.isFileURL, url.lastPathComponent == location.name,
                  (try? isCurrent(location.directories)) == true else { return false }
            let opened = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard opened >= 0 else { return false }
            defer { close(opened) }
            guard let actual = try? fingerprint(opened), actual.device == device,
                  actual.inode == inode,
                  (try? validateManagedFile(opened)) != nil,
                  (try? isCurrent(opened, at: location)) == true,
                  (try? readAll(opened)) == expected,
                  (try? fingerprint(opened)) == actual else { return false }
            var pathAttributes = stat()
            guard lstat(url.path, &pathAttributes) == 0,
                  pathAttributes.st_mode & S_IFMT == S_IFREG,
                  pathAttributes.st_dev == device, pathAttributes.st_ino == inode,
                  (try? isCurrent(opened, at: location)) == true else { return false }
            return true
        }
        return MoveRecoveryRequired(name: location.name, validate: validate, contents: { expected })
    }
    struct MoveAppendIncomplete: Error {}

    static func moveSnapshot(in root: VaultDirectoryAnchor, relativePath: String) throws -> MoveSnapshot {
        let location = try openLocation(root: root, relativePath: relativePath)
        let descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        return try withLockedDescriptor(descriptor) {
            _ = try validateManagedFile(descriptor)
            let initial = try fingerprint(descriptor)
            let contents = try readAll(descriptor)
            guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == initial else {
                throw POSIXError(.EAGAIN)
            }
            return MoveSnapshot(contents: contents, fingerprint: initial)
        }
    }

    /// Same locked, staged swap used by session rewrites; never truncate the original inode.
    /// A non-cooperating editor can still replace the note between the last check and the swap;
    /// then its file is swapped back into place, never deleted, and the replace fails with EAGAIN.
    static func replaceContents(_ contents: Data, matching snapshot: MoveSnapshot,
                                in root: VaultDirectoryAnchor, relativePath: String,
                                beforeSwap: (() throws -> Void)? = nil, beforeCleanup: (() -> Void)? = nil,
                                afterCleanupFailure: (() -> Void)? = nil,
                                confirmDestination: (() throws -> Void)? = nil,
                                retainDisplaced: Bool = false) throws {
        let location = try openLocation(root: root, relativePath: relativePath)
        let descriptor = openat(location.parentDescriptor, location.name, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        try withLockedDescriptor(descriptor) {
            let attributes = try validateManagedFile(descriptor)
            guard attributes.st_mode & 0o222 != 0 else { throw POSIXError(.EACCES) }
            guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == snapshot.fingerprint,
                  try readAll(descriptor) == snapshot.contents else { throw POSIXError(.EAGAIN) }
            let name = ".note-\(UUID().uuidString).pending"
            let temporary = FileLocation(directories: location.directories, name: name)
            let staged = openat(location.parentDescriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard staged >= 0 else { throw posixError() }
            // The temporary name holds the staged copy, or our validated original after the swap.
            var removeTemporary = true
            defer { if removeTemporary { _ = unlinkat(location.parentDescriptor, name, 0) } }
            try withLockedDescriptor(staged) {
                try writeAll(contents, to: staged)
                guard fchmod(staged, attributes.st_mode & 0o7777) == 0,
                      fcopyfile(descriptor, staged, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else { throw posixError() }
                guard fsync(staged) == 0 else { throw posixError() }
                _ = try validateManagedFile(staged)
                _ = try validateManagedFile(descriptor)
                guard try isCurrent(staged, at: temporary), try isCurrent(descriptor, at: location),
                      try isCurrent(location.directories), try fingerprint(descriptor) == snapshot.fingerprint,
                      try readAll(descriptor) == snapshot.contents else { throw POSIXError(.EAGAIN) }
                try beforeSwap?()
                let stagedFingerprint = try fingerprint(staged)
                guard renameatx_np(location.parentDescriptor, name, location.parentDescriptor, location.name,
                                   UInt32(RENAME_SWAP)) == 0 else { throw posixError() }
                func restoreDisplaced() -> Bool {
                    guard (try? isCurrent(staged, at: location)) == true,
                          let current = try? fingerprint(staged),
                          current.size == stagedFingerprint.size,
                          current.modified.tv_sec == stagedFingerprint.modified.tv_sec,
                          current.modified.tv_nsec == stagedFingerprint.modified.tv_nsec,
                          (try? readAll(staged)) == contents,
                          renameatx_np(location.parentDescriptor, name, location.parentDescriptor, location.name,
                                       UInt32(RENAME_SWAP)) == 0 else { return false }
                    removeTemporary = (try? isCurrent(staged, at: temporary)) == true
                    return removeTemporary
                }
                let displaced = try? fingerprint(descriptor)
                let displacedIsOriginal = (try? isCurrent(descriptor, at: temporary)) == true && displaced.map {
                    $0.size == snapshot.fingerprint.size && $0.modified.tv_sec == snapshot.fingerprint.modified.tv_sec &&
                        $0.modified.tv_nsec == snapshot.fingerprint.modified.tv_nsec
                } == true
                guard displacedIsOriginal, (try? readAll(descriptor)) == snapshot.contents else {
                    // Restore whatever we displaced; keep the temporary name unless it is our staged copy.
                    removeTemporary = false
                    guard restoreDisplaced() else { throw recoveryRequired(at: temporary, descriptor: descriptor, expected: snapshot.contents) }
                    throw POSIXError(.EAGAIN)
                }
                do {
                    try confirmDestination?()
                } catch {
                    removeTemporary = false
                    guard restoreDisplaced() else { throw recoveryRequired(at: temporary, descriptor: descriptor, expected: snapshot.contents) }
                    throw error
                }
                removeTemporary = false
                beforeCleanup?()
                if retainDisplaced {
                    // The original remains named beside the source until manually removed.
                    afterCleanupFailure?()
                    do {
                        try confirmDestination?()
                        let originalFingerprint = try fingerprint(descriptor)
                        guard try isCurrent(location.directories), try isCurrent(descriptor, at: temporary),
                              try readAll(descriptor) == snapshot.contents,
                              try fingerprint(descriptor) == originalFingerprint,
                              try isCurrent(descriptor, at: temporary),
                              fsync(location.parentDescriptor) == 0 else { throw POSIXError(.EAGAIN) }
                    } catch {
                        throw recoveryRequired(at: temporary, descriptor: descriptor, expected: snapshot.contents)
                    }
                    return
                }
                try releaseDisplaced(descriptor, at: temporary, snapshot: snapshot)
            }
        }
    }

    // Preserve intervening writes to a rollback candidate after it is unlinked.
    private static func releaseDisplaced(_ descriptor: Int32, at temporary: FileLocation, snapshot: MoveSnapshot) throws {
        let parent = temporary.parentDescriptor
        guard (try? isCurrent(descriptor, at: temporary)) == true,
              unlinkat(parent, temporary.name, 0) == 0 else {
            throw recoveryRequired(at: temporary, descriptor: descriptor, expected: snapshot.contents)
        }
        let displaced = (try? readAll(descriptor)) ?? snapshot.contents
        if displaced != snapshot.contents {
            let recovery = openat(parent, temporary.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard recovery >= 0 else { throw MoveRecoveryRequired(name: nil, contents: { displaced }) }
            defer { close(recovery) }
            do {
                try writeAll(displaced, to: recovery)
                _ = fsync(recovery)
            } catch { throw MoveRecoveryRequired(name: nil, contents: { displaced }) }
            _ = fsync(parent)
            throw recoveryRequired(at: temporary, descriptor: recovery, expected: displaced)
        }
        _ = fsync(parent)
    }

    /// Never truncate or unlink a live destination. Swap an existing note back to its
    /// previous bytes, or isolate a created note and inspect what was actually moved.
    static func removeAppended(_ appended: AppendedBytes, in root: VaultDirectoryAnchor, relativePath: String,
                               beforeIsolation: (() -> Void)? = nil) throws -> Bool {
        guard appended.safeToRollback else { return false }
        let snapshot = try moveSnapshot(in: root, relativePath: relativePath)
        guard snapshot.fingerprint == appended.fingerprint else { return false }
        if !appended.created {
            try replaceContents(snapshot.contents.prefix(Int(appended.offset)), matching: snapshot,
                                in: root, relativePath: relativePath, beforeSwap: beforeIsolation)
            return true
        }
        let location = try openLocation(root: root, relativePath: relativePath)
        let descriptor = openat(location.parentDescriptor, location.name, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return false }
        guard descriptor >= 0 else { throw posixError() }
        return try withLockedDescriptor(descriptor) {
            guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == appended.fingerprint else { return false }
            _ = try validateManagedFile(descriptor)
            let name = ".note-\(UUID().uuidString).pending"
            let temporary = FileLocation(directories: location.directories, name: name)
            let parent = location.parentDescriptor
            beforeIsolation?()
            guard renameatx_np(parent, location.name, parent, name, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
            guard (try? isCurrent(descriptor, at: temporary)) == true,
                  (try? readAll(descriptor)) == snapshot.contents else {
                guard renameatx_np(parent, name, parent, location.name, UInt32(RENAME_EXCL)) == 0 else {
                    throw recoveryRequired(at: temporary, descriptor: descriptor, expected: snapshot.contents)
                }
                return false
            }
            try releaseDisplaced(descriptor, at: temporary, snapshot: snapshot)
            return true
        }
    }

    /// Rewrites a session heading without truncating the original inode, then
    /// moves it within its existing directory without replacing another name.
    /// Keep the old inode at the temporary name until the exclusive move succeeds
    /// so a collision can restore the original bytes atomically.
    static func renameSession(in root: VaultDirectoryAnchor, relativePath: String,
                              newName: String, title: String,
                              beforeInstall: @Sendable (SessionRenameStage) throws -> Void,
                              afterSwap: (@Sendable () throws -> Void)? = nil) throws {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard !newName.isEmpty, !newName.contains("/"), !newName.contains("\\"),
              !newName.contains("\0"), newName != ".", newName != ".." else { throw POSIXError(.EPERM) }
        guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
        // Cooperating renames serialize their folded-name checks as well as the
        // kernel's exclusive destination check (also needed on case-sensitive volumes).
        guard flock(location.parentDescriptor, LOCK_EX) == 0 else { throw posixError() }
        defer { flock(location.parentDescriptor, LOCK_UN) }
        let descriptor = openat(location.parentDescriptor, location.name,
                                O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        try withLockedDescriptor(descriptor) {
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
            let initial = try fingerprint(descriptor)
            let contents = try readAll(descriptor)
            let rewritten = try sessionHeading(title, replacing: contents)
            let directory = (relativePath as NSString).deletingLastPathComponent
            if newName != location.name, newName.caseInsensitiveCompare(location.name) == .orderedSame {
                throw SessionStoreError.caseOnlyRename
            }
            func collides(_ names: [String]) -> Bool {
                names.contains { $0 != location.name && $0.caseInsensitiveCompare(newName) == .orderedSame }
            }
            guard !collides(try listManagedDirectoryNames(in: root, relativePath: directory)) else { throw POSIXError(.EEXIST) }
            let temporaryName = sessionTemporaryName(UUID())
            let temporary = FileLocation(directories: location.directories, name: temporaryName)
            let temporaryDescriptor = openat(location.parentDescriptor, temporaryName,
                                             O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard temporaryDescriptor >= 0 else { throw posixError() }
            var retainTemporary = false
            defer { if !retainTemporary { _ = unlinkat(location.parentDescriptor, temporaryName, 0) } }
            try withLockedDescriptor(temporaryDescriptor) {
                _ = try validateManagedFile(temporaryDescriptor)
                try writeAll(rewritten, to: temporaryDescriptor)
                guard fsync(temporaryDescriptor) == 0 else { throw posixError() }
                let staged = try validateManagedFile(temporaryDescriptor)
                try beforeInstall(SessionRenameStage(
                    original: ManagedFileIdentity(device: UInt64(truncatingIfNeeded: initial.device), inode: UInt64(truncatingIfNeeded: initial.inode)),
                    installed: ManagedFileIdentity(device: UInt64(truncatingIfNeeded: staged.st_dev), inode: UInt64(truncatingIfNeeded: staged.st_ino)),
                    temporaryName: temporaryName))
                let finalNames = try listManagedDirectoryNames(in: root, relativePath: directory)
                guard !collides(finalNames) else {
                    throw POSIXError(.EEXIST)
                }
                _ = try validateManagedFile(descriptor)
                _ = try validateManagedFile(temporaryDescriptor)
                guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == initial,
                      try isCurrent(temporaryDescriptor, at: temporary) else { throw POSIXError(.EAGAIN) }
                guard renameatx_np(location.parentDescriptor, temporaryName,
                                   location.parentDescriptor, location.name, UInt32(RENAME_SWAP)) == 0 else { throw posixError() }
                // The rewritten descriptor is now the visible note; the original
                // remains locked at the temporary name until the transaction ends.
                do {
                    try afterSwap?()
                    guard try isCurrent(temporaryDescriptor, at: location),
                          try isCurrent(descriptor, at: temporary) else { throw POSIXError(.EAGAIN) }
                    _ = try validateManagedFile(temporaryDescriptor)
                    if newName != location.name {
                        guard renameatx_np(location.parentDescriptor, location.name,
                                           location.parentDescriptor, newName, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
                    }
                    let installed = FileLocation(directories: location.directories, name: newName)
                    _ = try validateManagedFile(temporaryDescriptor)
                    guard try isCurrent(temporaryDescriptor, at: installed), try isCurrent(location.directories) else {
                        throw POSIXError(.EAGAIN)
                    }
                } catch {
                    if error is SessionRenameInterruption { retainTemporary = true; throw error }
                    // Never overwrite a replacement made by a non-cooperating editor.
                    if (try? isCurrent(temporaryDescriptor, at: location)) == true,
                       (try? isCurrent(descriptor, at: temporary)) == true {
                        guard renameatx_np(location.parentDescriptor, temporaryName,
                                           location.parentDescriptor, location.name, UInt32(RENAME_SWAP)) == 0 else { throw posixError() }
                    } else { retainTemporary = true }
                    throw error
                }
                _ = fsync(location.parentDescriptor)
            }
        }
    }

    static func removeSessionTemporary(in root: VaultDirectoryAnchor, relativePath: String,
                                       identities: [ManagedFileIdentity]) throws {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard sessionTemporaryID(location.name) != nil else { throw POSIXError(.EPERM) }
        let descriptor = openat(location.parentDescriptor, location.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return }
        guard descriptor >= 0 else { throw posixError() }
        try withLockedDescriptor(descriptor) {
            let value = try validateManagedFile(descriptor)
            let identity = ManagedFileIdentity(device: UInt64(truncatingIfNeeded: value.st_dev), inode: UInt64(truncatingIfNeeded: value.st_ino))
            guard identities.contains(identity) else { return }
            guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
            guard unlinkat(location.parentDescriptor, location.name, 0) == 0 else { throw posixError() }
        }
    }

    private static func sessionHeading(_ title: String, replacing contents: Data) throws -> Data {
        // Work in bytes: Swift treats CRLF as one Character, and converting the
        // body through String could change invalid UTF-8 or newline bytes.
        let bomCount = contents.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        let body = contents.dropFirst(bomCount)
        var rewritten = Data(contents.prefix(bomCount))
        rewritten.append(Data("# \(title)".utf8))
        if body.starts(with: [0x23, 0x20]) {
            let end = body.firstIndex(of: 0x0A) ?? contents.endIndex
            if end > body.startIndex, contents[end - 1] == 0x0D { rewritten.append(0x0D) }
            rewritten.append(contents[end...])
        } else {
            let newline = contents.range(of: Data([0x0D, 0x0A])) == nil ? Data([0x0A]) : Data([0x0D, 0x0A])
            rewritten.append(newline)
            rewritten.append(newline)
            rewritten.append(body)
        }
        return rewritten
    }

    /// Replaces a snapshot while holding the same inode lock as append.
    static func rewrite(root: VaultDirectoryAnchor, relativePath: String, at url: URL,
                        beforeWrite: (@Sendable (URL) -> Void)?, afterWrite: (@Sendable (URL) -> Void)?,
                        transform: (String) throws -> String) throws {
        for attempt in 1...attempts {
            do {
                let location = try openLocation(root: root, relativePath: relativePath)
                let descriptor = openat(location.parentDescriptor, location.name,
                                        O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { throw posixError() }
                try withLockedDescriptor(descriptor) {
                    guard try isCurrent(descriptor, at: location) else { throw POSIXError(.EAGAIN) }
                    let originalMode = try validateManagedFile(descriptor).st_mode & 0o7777
                    let initial = try fingerprint(descriptor)
                    let original = try readAll(descriptor)
                    // String(data:encoding:) drops a leading BOM, so strip it here and restore it on write.
                    let hasBOM = original.starts(with: [0xEF, 0xBB, 0xBF])
                    guard let contents = String(data: original.dropFirst(hasBOM ? 3 : 0), encoding: .utf8) else {
                        throw CocoaError(.fileReadInapplicableStringEncoding)
                    }
                    var rewritten = hasBOM ? Data([0xEF, 0xBB, 0xBF]) : Data()
                    rewritten.append(Data(try transform(contents).utf8))
                    guard rewritten != original else { return }
                    let temporaryName = ".note-\(UUID().uuidString).pending"
                    let temporary = FileLocation(directories: location.directories, name: temporaryName)
                    let staged = openat(location.parentDescriptor, temporaryName,
                                        O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard staged >= 0 else { throw posixError() }
                    try withLockedDescriptor(staged) {
                        var discard: Int32? = staged
                        defer {
                            if let discard, (try? isCurrent(discard, at: temporary)) == true {
                                _ = unlinkat(location.parentDescriptor, temporaryName, 0)
                            }
                            _ = fsync(location.parentDescriptor)
                        }
                        _ = try validateManagedFile(staged)
                        try writeAll(rewritten, to: staged)
                        copyMetadata(from: descriptor, mode: originalMode, to: staged)
                        guard fsync(staged) == 0 else { throw posixError() }
                        _ = try validateManagedFile(descriptor, at: location)
                        guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == initial,
                              try isCurrent(staged, at: temporary) else { throw POSIXError(.EAGAIN) }
                        beforeWrite?(url)
                        guard renameatx_np(location.parentDescriptor, temporaryName,
                                           location.parentDescriptor, location.name, UInt32(RENAME_SWAP)) == 0 else {
                            if errno == ENOENT { throw POSIXError(.EAGAIN) }
                            throw posixError()
                        }
                        // The swap keeps the file that was actually at the path, even if
                        // an editor replaced it after the final pre-install check.
                        discard = nil
                        afterWrite?(url)
                        do {
                            guard try isCurrent(descriptor, at: temporary),
                                  try validateManagedFile(descriptor).st_mode & 0o7777 == originalMode,
                                  try readAll(descriptor) == original else { throw POSIXError(.EAGAIN) }
                        } catch {
                            // If another editor changed the staged file, keep both versions.
                            // Check again after rollback in case that change raced the swap.
                            guard (try? isCurrent(staged, at: location)) == true,
                                  (try? readAll(staged)) == rewritten,
                                  renameatx_np(location.parentDescriptor, temporaryName,
                                               location.parentDescriptor, location.name, UInt32(RENAME_SWAP)) == 0,
                                  (try? isCurrent(staged, at: temporary)) == true,
                                  (try? readAll(staged)) == rewritten else {
                                logger.error("Couldn't roll back note rewrite. Retained \(temporaryName, privacy: .public) beside \(url.path, privacy: .private)")
                                throw POSIXError(.EBUSY)
                            }
                            discard = staged
                            throw error
                        }
                        discard = descriptor
                        guard try isCurrent(staged, at: location) else { throw POSIXError(.EAGAIN) }
                    }
                }
                return
            } catch let error as POSIXError where error.code == .EAGAIN && attempt < attempts {
                continue
            }
        }
    }

    /// Carries the note's permission bits and extended attributes (Finder tags) onto the staged
    /// replacement. A failure is logged and skipped so the save still lands.
    private static func copyMetadata(from original: Int32, mode: mode_t, to staged: Int32) {
        if fchmod(staged, mode) != 0 {
            let code = errno
            logger.error("Note mode was not preserved (errno \(code, privacy: .public))")
        }
        if fcopyfile(original, staged, nil, copyfile_flags_t(COPYFILE_XATTR)) != 0 {
            let code = errno
            logger.error("Note extended attributes were not preserved (errno \(code, privacy: .public))")
        }
    }

    /// Bytes one `append` added, so a move can undo exactly them while the note is unchanged since.
    struct AppendedBytes {
        let offset: UInt64
        let created: Bool
        let fingerprint: Fingerprint
        let safeToRollback: Bool
    }

    /// Returns nil when the block was already saved and nothing was written.
    @discardableResult
    static func append(block: String, header: String, root: VaultDirectoryAnchor, relativePath: String, to url: URL, cache: inout AppendCache, identityPrefix: String,
                       unlessMarkerExists marker: String? = nil, markerIsIdentity: Bool = false,
                       savedNoteMarker: String? = nil, sourceHeading: String? = nil, equivalentBlocks: [String] = [], calendar: Calendar = .current,
                       beforeWrite: (@Sendable (URL) -> Void)? = nil,
                       afterWrite: (@Sendable (URL) -> Void)? = nil,
                       trackRollback: Bool = false,
                       beforeReceipt: (@Sendable (URL) -> Void)? = nil) throws -> AppendedBytes? {
        if savedNoteMarker != nil { try createCompleteNote(Data((header + block).utf8), root: root, relativePath: relativePath) }
        let blockData = Data(block.utf8)
        // Once a locked inode was replaced or unlinked, never recreate the path: a rename
        // may have moved the note away, and a recreated file would be a stray duplicate.
        var sawReplacement = false
        for attempt in 0..<attempts {
            let location = try openLocation(root: root, relativePath: relativePath)
            guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
            var descriptor: Int32 = -1
            var created = false
            var appendedBytes: AppendedBytes?
            if !sawReplacement {
                descriptor = openat(location.parentDescriptor, location.name,
                                    O_RDWR | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                created = descriptor >= 0
            }
            if sawReplacement || (descriptor < 0 && errno == EEXIST) {
                descriptor = openat(location.parentDescriptor, location.name,
                                    O_RDWR | O_APPEND | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            }
            if descriptor < 0, errno == ENOENT {
                if sawReplacement { throw POSIXError(.ENOENT) }
                continue
            }
            guard descriptor >= 0 else { throw posixError() }
            let current = try withLockedDescriptor(descriptor) {
                // Inspect the locked inode, rather than a path an editor may have replaced.
                let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
                // A rename or editor save while we waited for the lock leaves an
                // unlinked inode (nlink 0); retry rather than fail its validation.
                do { _ = try validateManagedFile(descriptor) }
                catch let error as POSIXError where error.code == .EPERM {
                    guard try isReplacedManagedFile(descriptor, at: location) else { throw error }
                    sawReplacement = true
                    return false
                }
                let initial = try fingerprint(descriptor)
                let end = UInt64(initial.size)
                var state = cache.take(url.path, matching: initial)
                var contents: Data?
                var emittedBlock = block
                if marker != nil || sourceHeading != nil || attempt > 0 {
                    if state == nil {
                        try reader.seek(toOffset: 0)
                        let data = try reader.readToEnd() ?? Data()
                        contents = data
                        cache.recordScan()
                        var scanned = AppendState(fingerprint: initial)
                        scanned.consume(data, at: 0, calendar: calendar)
                        if scanned.markerCount <= AppendCache.markerLimit,
                           scanned.source.retainedByteCount <= AppendCache.sourceByteLimit { state = scanned }
                    }
                    let alreadySaved: Bool
                    if let state {
                        alreadySaved = try matches(state: state, identity: identityPrefix, savedNoteMarker: markerIsIdentity ? identityPrefix + " " : savedNoteMarker,
                                                   blocks: [blockData] + equivalentBlocks.map { Data($0.utf8) }, descriptor: descriptor)
                    } else {
                        let contents = contents ?? Data()
                        alreadySaved = (markerIsIdentity && contents.range(of: Data((identityPrefix + " ").utf8)) != nil) || (savedNoteMarker.map { contents.range(of: Data($0.utf8)) != nil } ?? false) ||
                            contents.range(of: blockData) != nil || equivalentBlocks.contains { contents.range(of: Data($0.utf8)) != nil }
                    }
                    // An independently created note keeps its identity even when
                    // the user has subsequently edited its body in another app.
                    // A marker alone can be left by a failed write; that path truncates its bytes back.
                    // A crash, kill or power loss mid-write can still leave a marker without its body.
                    if alreadySaved {
                        guard try isCurrent(descriptor, at: location) else { sawReplacement = true; return false }
                        guard try fingerprint(descriptor) == initial else { return false }
                        if let state { cache.store(state, at: url.path) }
                        return true
                    }
                    if let sourceHeading {
                        let needsHeading = state?.source.needsHeading(sourceHeading, calendar: calendar) ??
                            NoteParser.needsSourceHeading(sourceHeading, contents: String(decoding: contents ?? Data(), as: UTF8.self), calendar: calendar)
                        if needsHeading { emittedBlock = CaptureFormat.sourceHeadingPrefix + sourceHeading + "\n" + block }
                    }
                }
                let prefix: String
                if end == 0 { prefix = header }
                else {
                    try reader.seek(toOffset: end - min(2, end))
                    let tail = try reader.read(upToCount: 2) ?? Data()
                    prefix = tail.suffix(2) == Data([10, 10]) ? "" : (tail.last == 10 ? "\n" : "\n\n")
                }
                let appended = Data((prefix + emittedBlock).utf8)
                // Non-cooperating external editors can change the inode despite
                // flock. Recompute both replay and source decisions on mutation.
                beforeWrite?(url)
                guard try isCurrent(descriptor, at: location) else { sawReplacement = true; return false }
                guard try fingerprint(descriptor) == initial else { return false }
                do { _ = try validateManagedFile(descriptor) }
                catch let error as POSIXError where error.code == .EPERM {
                    guard try isReplacedManagedFile(descriptor, at: location) else { throw error }
                    sawReplacement = true
                    return false
                }
                let originalBytes = trackRollback ? try readAll(descriptor) : Data()
                if trackRollback, try fingerprint(descriptor) != initial { return false }
                do {
                    try writeAll(appended, to: descriptor)
                } catch {
                    // A concurrent editor may have appended through another descriptor.
                    // Leave all bytes in place when a move's append fails.
                    if trackRollback { throw MoveAppendIncomplete() }
                    // A failed append can leave a valid note marker followed by
                    // only part of its body. Retries intentionally accept that
                    // marker after a successful save, including after the body
                    // is edited elsewhere, so remove this attempt's bytes before
                    // allowing the error to trigger a journal replay.
                    // If rollback fails, still surface the original write error.
                    if ftruncate(descriptor, off_t(end)) != 0 {
                        let code = errno
                        logger.error("Append rollback failed (errno \(code, privacy: .public)); partial bytes may remain")
                    }
                    throw error
                }
                beforeReceipt?(url)
                let written = try fingerprint(descriptor)
                let safeToRollback = try trackRollback && (readAll(descriptor) == originalBytes + appended && fingerprint(descriptor) == written)
                appendedBytes = AppendedBytes(offset: end, created: created, fingerprint: written, safeToRollback: safeToRollback)
                afterWrite?(url)
                let current = try isCurrent(descriptor, at: location)
                if current, var state, written.size == initial.size + off_t(appended.count),
                   try fingerprint(descriptor) == written {
                    state.consume(appended, at: end, calendar: calendar)
                    state.fingerprint = written
                    cache.store(state, at: url.path)
                }
                if !current { sawReplacement = true }
                return current
            }
            if current { return appendedBytes }
            // A replacement or detected in-place edit invalidated our view. Retry
            // from current bytes, including editors that copied our append forward.
        }
        throw POSIXError(.EAGAIN)
    }

    /// Installs a new asset without following or replacing an existing entry.
    /// Returns false when the generated name was already occupied.
    static func createAsset(_ data: Data, in root: VaultDirectoryAnchor, relativePath: String) throws -> Bool {
        let location = try openLocation(root: root, relativePath: relativePath, createDirectories: true)
        return try installAsset(data, at: location, replacing: nil, expected: nil)
    }

    /// Replays a journaled image. Existing files are read through a validated
    /// descriptor and incomplete content is replaced atomically in the same dir.
    static func ensureAsset(_ data: Data, in root: VaultDirectoryAnchor, relativePath: String) throws {
        for _ in 0..<attempts {
            let location = try openLocation(root: root, relativePath: relativePath, createDirectories: true)
            guard try isCurrent(location.directories) else { continue }
            let descriptor = openat(location.parentDescriptor, location.name,
                                    O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0, errno == ENOENT {
                if try installAsset(data, at: location, replacing: nil, expected: nil) { return }
                continue
            }
            guard descriptor >= 0 else { throw posixError() }
            do {
                try withLockedDescriptor(descriptor) {
                    _ = try validateManagedFile(descriptor)
                    let initial = try fingerprint(descriptor)
                    let currentData = try readAll(descriptor)
                    guard try isCurrent(descriptor, at: location), try fingerprint(descriptor) == initial else {
                        throw POSIXError(.EAGAIN)
                    }
                    if currentData == data { return }
                    _ = try installAsset(data, at: location, replacing: descriptor, expected: initial)
                }
                return
            } catch let error as POSIXError where error.code == .EAGAIN {
                continue
            }
        }
        throw POSIXError(.EAGAIN)
    }

    private static func installAsset(_ data: Data, at location: FileLocation, replacing existing: Int32?, expected: Fingerprint?) throws -> Bool {
        guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
        let temporaryName = ".asset-\(UUID().uuidString).pending"
        let temporaryLocation = FileLocation(directories: location.directories, name: temporaryName)
        let descriptor = openat(location.parentDescriptor, temporaryName,
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        var removeTemporary = true
        defer {
            if removeTemporary { _ = unlinkat(location.parentDescriptor, temporaryName, 0) }
        }
        return try withLockedDescriptor(descriptor) {
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(location.directories), try isCurrent(descriptor, at: temporaryLocation) else {
                throw POSIXError(.EAGAIN)
            }
            try writeAll(data, to: descriptor)
            let temporaryAttributes = try validateManagedFile(descriptor)
            let temporaryIdentity = FileIdentity(temporaryAttributes)
            guard try isCurrent(descriptor, at: temporaryLocation), try isCurrent(location.directories) else {
                throw POSIXError(.EAGAIN)
            }

            if let existing {
                guard let expected, try isCurrent(existing, at: location), try fingerprint(existing) == expected else {
                    throw POSIXError(.EAGAIN)
                }
                _ = try validateManagedFile(existing)
                guard renameat(location.parentDescriptor, temporaryName, location.parentDescriptor, location.name) == 0 else {
                    throw posixError()
                }
                removeTemporary = false
            } else {
                guard linkat(location.parentDescriptor, temporaryName, location.parentDescriptor, location.name, 0) == 0 else {
                    if errno == EEXIST { return false }
                    throw posixError()
                }
                guard unlinkat(location.parentDescriptor, temporaryName, 0) == 0 else { throw posixError() }
                removeTemporary = false
            }

            let installed = openat(location.parentDescriptor, location.name,
                                   O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard installed >= 0 else { throw posixError() }
            defer { close(installed) }
            let installedAttributes = try validateManagedFile(installed)
            guard FileIdentity(installedAttributes) == temporaryIdentity,
                  try isCurrent(installed, at: location), try isCurrent(location.directories) else {
                throw POSIXError(.EAGAIN)
            }
            return true
        }
    }

    private static func readAll(_ descriptor: Int32) throws -> Data {
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try reader.seek(toOffset: 0)
        return try reader.readToEnd() ?? Data()
    }

    private static func fingerprint(_ descriptor: Int32) throws -> Fingerprint {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw posixError() }
        return Fingerprint(device: value.st_dev, inode: value.st_ino, size: value.st_size,
                           modified: value.st_mtimespec, changed: value.st_ctimespec)
    }

    private static func matches(state: AppendState, identity: String, savedNoteMarker: String?, blocks: [Data], descriptor: Int32) throws -> Bool {
        let identityData = Data(identity.utf8)
        for offset in state.markers[identity] ?? [] {
            if let savedNoteMarker, try equals(Data(savedNoteMarker.utf8), at: offset, descriptor: descriptor) { return true }
            for block in blocks {
                guard let marker = block.range(of: identityData), offset >= UInt64(marker.lowerBound) else { continue }
                if try equals(block, at: offset - UInt64(marker.lowerBound), descriptor: descriptor) { return true }
            }
        }
        return false
    }

    private static func equals(_ expected: Data, at offset: UInt64, descriptor: Int32) throws -> Bool {
        var actual = Data(count: expected.count)
        let count = try actual.withUnsafeMutableBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return 0 }
            var readCount = 0
            while readCount < bytes.count {
                let result = pread(descriptor, base.advanced(by: readCount), bytes.count - readCount, off_t(offset) + off_t(readCount))
                if result < 0, errno == EINTR { continue }
                guard result >= 0 else { throw posixError() }
                if result == 0 { break }
                readCount += result
            }
            return readCount
        }
        return count == expected.count && actual == expected
    }

    /// Publish a new root note only after its entire header/body has been written
    /// under the lock. Thus a crash cannot expose a saved marker with a short body.
    /// link() installs without replacing a file that appeared since title routing.
    private static func createCompleteNote(_ data: Data, root: VaultDirectoryAnchor, relativePath: String) throws {
        // An existing note replaced while we waited for its lock is reopened, not failed. After
        // that, a missing path means the note moved away: fail rather than recreate a stray copy.
        var sawReplacement = false
        for _ in 0..<attempts {
            if try createCompleteNoteOnce(data, root: root, relativePath: relativePath, mayCreate: !sawReplacement) { return }
            sawReplacement = true
        }
        throw POSIXError(.EAGAIN)
    }

    /// Returns false when the existing note's inode was replaced under the lock and the caller should retry.
    private static func createCompleteNoteOnce(_ data: Data, root: VaultDirectoryAnchor, relativePath: String,
                                               mayCreate: Bool) throws -> Bool {
        let location = try openLocation(root: root, relativePath: relativePath)
        guard try isCurrent(location.directories) else { throw POSIXError(.EAGAIN) }
        let existing = openat(location.parentDescriptor, location.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if existing >= 0 {
            return try withLockedDescriptor(existing) {
                do { _ = try validateManagedFile(existing) }
                catch let error as POSIXError where error.code == .EPERM {
                    guard try isReplacedManagedFile(existing, at: location) else { throw error }
                    return false
                }
                // Renamed away or replaced since the open (even with a valid link count): retry.
                return try isCurrent(existing, at: location)
            }
        }
        if errno != ENOENT { throw posixError() }
        guard mayCreate else { throw POSIXError(.ENOENT) }

        let temporaryName = ".note-\(UUID().uuidString).pending"
        let temporaryLocation = FileLocation(directories: location.directories, name: temporaryName)
        let descriptor = openat(location.parentDescriptor, temporaryName,
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        var removeTemporary = true
        defer {
            if removeTemporary { _ = unlinkat(location.parentDescriptor, temporaryName, 0) }
        }
        try withLockedDescriptor(descriptor) {
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(location.directories), try isCurrent(descriptor, at: temporaryLocation) else {
                throw POSIXError(.EAGAIN)
            }
            try writeAll(data, to: descriptor)
            _ = try validateManagedFile(descriptor)
            guard try isCurrent(descriptor, at: temporaryLocation), try isCurrent(location.directories) else {
                throw POSIXError(.EAGAIN)
            }
            if linkat(location.parentDescriptor, temporaryName, location.parentDescriptor, location.name, 0) != 0 {
                if errno != EEXIST { throw posixError() }
            } else {
                guard unlinkat(location.parentDescriptor, temporaryName, 0) == 0 else { throw posixError() }
                removeTemporary = false
                let installed = openat(location.parentDescriptor, location.name,
                                       O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard installed >= 0 else { throw posixError() }
                defer { close(installed) }
                _ = try validateManagedFile(installed)
                guard try isCurrent(installed, at: location) else { throw POSIXError(.EAGAIN) }
            }
        }
        return true
    }

    private static func withLockedDescriptor<T>(_ descriptor: Int32, operation: () throws -> T) throws -> T {
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw posixError() }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// Entries that vanish or become unreadable mid-scan are skipped so one stale
    /// entry does not fail the whole listing.
    static func isAbsentErrno(_ code: Int32) -> Bool {
        code == EACCES || code == ELOOP || code == ENOENT || code == ENOTDIR || code == EPERM
    }

    static func isAbsent(_ error: POSIXError) -> Bool {
        isAbsentErrno(error.code.rawValue)
    }

    static let sessionTemporaryPrefix = ".session-"
    static let sessionTemporarySuffix = ".pending"

    static func sessionTemporaryName(_ id: UUID) -> String {
        sessionTemporaryPrefix + id.uuidString + sessionTemporarySuffix
    }

    static func sessionTemporaryID(_ name: String) -> UUID? {
        guard name.hasPrefix(sessionTemporaryPrefix), name.hasSuffix(sessionTemporarySuffix) else { return nil }
        let middle = name.dropFirst(sessionTemporaryPrefix.count).dropLast(sessionTemporarySuffix.count)
        return UUID(uuidString: String(middle))
    }

    /// Writes the header of an empty note this call created and holds locked. A failed write
    /// removes the note again so a retry writes the full header; otherwise a cut-off header
    /// such as `# Fo` would stay and become the note's title.
    private static func writeNewFile(_ data: Data, to descriptor: Int32, at location: FileLocation) throws {
        do {
            try writeAll(data, to: descriptor)
        } catch {
            // If rollback fails, still surface the original write error.
            if ftruncate(descriptor, 0) != 0 {
                let code = errno
                logger.error("New note rollback failed (errno \(code, privacy: .public)); a partial header may remain")
            }
            if (try? isCurrent(descriptor, at: location)) == true {
                _ = unlinkat(location.parentDescriptor, location.name, 0)
            }
            throw error
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: written), bytes.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                written += count
            }
        }
    }
}
