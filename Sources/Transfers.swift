import Foundation
import Darwin

struct TransferProgress: Sendable {
    let name: String
    let completed: Int64
    let total: Int64
    let speed: Double

    var fraction: Double { total > 0 ? min(1, Double(completed) / Double(total)) : 0 }
    var remaining: TimeInterval? { speed > 0 ? Double(max(0, total - completed)) / speed : nil }

    static func timeLeft(_ interval: TimeInterval) -> String {
        let seconds = Int(min(ceil(max(0, interval)), Double(Int32.max)))
        let hours = seconds / 3600
        let minutes = (seconds / 60) % 60
        return ([hours > 0 ? "\(hours) h" : nil,
                 minutes > 0 ? "\(minutes) min" : nil,
                 "\(seconds % 60) s"].compactMap { $0 }).joined(separator: " ") + " left"
    }
}

final class TransferMeter {
    private(set) var total: Int64
    let update: @Sendable (TransferProgress) -> Void
    private let start = ProcessInfo.processInfo.systemUptime
    private var lastUpdate = 0.0
    private var bytes: Int64 = 0

    init(total: Int64, update: @escaping @Sendable (TransferProgress) -> Void) {
        self.total = total
        self.update = update
    }

    func skip(_ count: Int64) { total -= count }

    func report(_ name: String, bytes delta: Int = 0, force: Bool = false) {
        bytes += Int64(delta)
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastUpdate >= 0.12 else { return }
        lastUpdate = now
        update(TransferProgress(name: name, completed: bytes, total: total, speed: Double(bytes) / max(0.1, now - start)))
    }
}

struct CopyConflict: Sendable {
    struct Kind: Hashable, Sendable {
        let incomingFolder: Bool
        let existingFolder: Bool
        var canReplace = true
        var canMerge: Bool { incomingFolder && existingFolder }
    }

    enum Choice: Sendable { case replace, keepBoth, merge, skip, cancel }

    struct Resolution: Sendable {
        let choice: Choice
        let applyToAll: Bool
    }

    let name: String
    let folder: String
    let kind: Kind
}

private final class ConflictChoices {
    var remembered: [CopyConflict.Kind: CopyConflict.Choice] = [:]
    let ask: @Sendable (CopyConflict) async -> CopyConflict.Resolution

    init(ask: @escaping @Sendable (CopyConflict) async -> CopyConflict.Resolution) {
        self.ask = ask
    }

    func choice(for conflict: CopyConflict) async -> CopyConflict.Choice {
        if let choice = remembered[conflict.kind] { return choice }
        let resolution = await ask(conflict)
        if resolution.applyToAll { remembered[conflict.kind] = resolution.choice }
        return resolution.choice
    }
}

final class Transfers: Sendable {
    private struct RemotePlan: Equatable {
        let entry: Entry
        let children: [RemotePlan]
        var total: Int64 { entry.directory ? children.reduce(0) { $0 + $1.total } : entry.size }
    }

    private struct LocalPlan {
        let url: URL
        let directory: Bool
        let size: Int64
        let children: [LocalPlan]
        var total: Int64 { directory ? children.reduce(0) { $0 + $1.total } : size }
    }

    let adb: ADB
    init(adb: ADB) { self.adb = adb }

    static func cacheFolder() throws -> URL {
        let manager = FileManager.default
        let base = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Android Files/Transfers", isDirectory: true)
        let folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func pruneCache() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Android Files/Transfers", isDirectory: true)
        guard let base, let folders = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        for folder in folders {
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  let date = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date < cutoff else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func download(_ items: [RemoteItem], into folder: URL,
                  update: @escaping @Sendable (TransferProgress) -> Void) throws -> [URL] {
        let plans = try items.map { try remotePlan($0.entry, serial: $0.serial) }
        let meter = TransferMeter(total: plans.reduce(0) { $0 + $1.total }, update: update)
        var results: [URL] = []
        for (item, plan) in zip(items, plans) {
            let name = item.entry.name
            let destination = try availableName(name) {
                try localExists(folder.appendingPathComponent($0))
            }
            let url = folder.appendingPathComponent(destination, isDirectory: item.entry.directory)
            try downloadNode(plan, serial: item.serial, to: url, meter: meter)
            results.append(url)
        }
        return results
    }

    func downloadResolvingConflicts(
        _ items: [RemoteItem], into folder: URL,
        ask: @escaping @Sendable (CopyConflict) async -> CopyConflict.Resolution,
        update: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let plans = try items.map { try remotePlan($0.entry, serial: $0.serial) }
        let meter = TransferMeter(total: plans.reduce(0) { $0 + $1.total }, update: update)
        let choices = ConflictChoices(ask: ask)
        for (item, plan) in zip(items, plans) {
            try await resolveDownload(plan, serial: item.serial, into: folder, meter: meter, choices: choices)
        }
    }

    func downloadResolvingPromise(
        _ item: RemoteItem, at promisedURL: URL,
        ask: @escaping @Sendable (CopyConflict) async -> CopyConflict.Resolution,
        update: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL? {
        let plan = try remotePlan(item.entry, serial: item.serial)
        let meter = TransferMeter(total: plan.total, update: update)
        return try await resolveDownload(plan, serial: item.serial, into: promisedURL.deletingLastPathComponent(),
                                         meter: meter, choices: ConflictChoices(ask: ask), keepingBothAt: promisedURL)
    }

    @discardableResult
    private func resolveDownload(_ plan: RemotePlan, serial: String, into folder: URL,
                                 meter: TransferMeter, choices: ConflictChoices, keepingBothAt reserved: URL? = nil) async throws -> URL? {
        let name = plan.entry.name
        let destination = folder.appendingPathComponent(name, isDirectory: plan.entry.directory)
        var existing = stat()
        guard lstat(destination.path, &existing) == 0 else {
            guard errno == ENOENT else { throw localError(destination) }
            try downloadNode(plan, serial: serial, to: destination, meter: meter)
            return destination
        }

        let kind = CopyConflict.Kind(incomingFolder: plan.entry.directory,
                                         existingFolder: existing.st_mode & S_IFMT == S_IFDIR)
        switch await choices.choice(for: CopyConflict(name: name, folder: folder.path, kind: kind)) {
        case .cancel:
            throw CancellationError()
        case .skip:
            meter.skip(plan.total)
            meter.report(name, force: true)
            return nil
        case .keepBoth:
            let copy: URL
            if let reserved, reserved.lastPathComponent != name, try !localExists(reserved) {
                copy = reserved
            } else {
                let available = try availableName(name) { try localExists(folder.appendingPathComponent($0)) }
                copy = folder.appendingPathComponent(available, isDirectory: plan.entry.directory)
            }
            try downloadNode(plan, serial: serial, to: copy, meter: meter)
            return copy
        case .merge:
            guard kind.canMerge else { throw ADBError("Only two folders can be merged.") }
            var current = stat()
            guard lstat(destination.path, &current) == 0, current.st_dev == existing.st_dev,
                  current.st_ino == existing.st_ino, current.st_mode & S_IFMT == S_IFDIR else {
                throw ADBError("\(name) changed while the copy was in progress.")
            }
            for child in plan.children {
                try await resolveDownload(child, serial: serial, into: destination, meter: meter, choices: choices)
            }
        case .replace:
            let staging = folder.appendingPathComponent(".android-files-" + UUID().uuidString, isDirectory: true)
            guard mkdir(staging.path, 0o700) == 0 else { throw localError(staging) }
            defer { try? FileManager.default.removeItem(at: staging) }
            let copy = staging.appendingPathComponent(name, isDirectory: plan.entry.directory)
            try downloadNode(plan, serial: serial, to: copy, meter: meter)
            var current = stat()
            guard lstat(destination.path, &current) == 0, current.st_dev == existing.st_dev,
                  current.st_ino == existing.st_ino else {
                throw ADBError("\(name) changed while the copy was in progress.")
            }
            // Swap whole folders after the replacement has downloaded successfully.
            let result = !kind.incomingFolder && !kind.existingFolder
                ? Darwin.rename(copy.path, destination.path)
                : renameatx_np(AT_FDCWD, copy.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP))
            guard result == 0 else { throw localError(destination) }
        }
        return destination
    }

    func download(_ item: RemoteItem, to destination: URL,
                 update: @escaping @Sendable (TransferProgress) -> Void) throws {
        let plan = try remotePlan(item.entry, serial: item.serial)
        let meter = TransferMeter(total: plan.total, update: update)
        try downloadNode(plan, serial: item.serial, to: destination, meter: meter)
    }

    func uploadResolvingConflicts(
        _ urls: [URL], to path: String, serial: String,
        ask: @escaping @Sendable (CopyConflict) async -> CopyConflict.Resolution,
        update: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let plans = try urls.map(localPlan)
        let meter = TransferMeter(total: plans.reduce(0) { $0 + $1.total }, update: update)
        let choices = ConflictChoices(ask: ask)
        for plan in plans {
            try await resolveUpload(plan, serial: serial, into: path, meter: meter, choices: choices)
        }
    }

    private func resolveUpload(_ plan: LocalPlan, serial: String, into folder: String,
                               meter: TransferMeter, choices: ConflictChoices) async throws {
        let name = plan.url.lastPathComponent
        let destination = remoteChild(folder, name)
        guard let existing = try adb.fileState(at: destination, serial: serial) else {
            try uploadNode(plan, serial: serial, to: destination, meter: meter)
            return
        }

        let kind = CopyConflict.Kind(incomingFolder: plan.directory, existingFolder: existing.entry.directory,
                                     canReplace: existing.entry.transferable)
        switch await choices.choice(for: CopyConflict(name: name, folder: folder, kind: kind)) {
        case .cancel:
            throw CancellationError()
        case .skip:
            meter.skip(plan.total)
            meter.report(name, force: true)
        case .keepBoth:
            let copy = try availableName(name) { try adb.exists(remoteChild(folder, $0), serial: serial) }
            try uploadNode(plan, serial: serial, to: remoteChild(folder, copy), meter: meter)
        case .merge:
            guard kind.canMerge, try adb.fileState(at: destination, serial: serial) == existing else {
                throw ADBError("\(name) changed before it could be merged.")
            }
            for child in plan.children {
                try await resolveUpload(child, serial: serial, into: destination, meter: meter, choices: choices)
            }
        case .replace:
            guard kind.canReplace else { throw ADBError("This Android item cannot be safely replaced.") }
            try replaceUpload(plan, existing: existing, serial: serial, meter: meter)
        }
    }

    private func replaceUpload(_ plan: LocalPlan, existing: ADB.FileState, serial: String, meter: TransferMeter) throws {
        // Keep a complete backup on the Mac before touching the destination.
        let original = try remotePlan(existing.entry, serial: serial, requireComplete: true)
        let directory = try Self.cacheFolder()
        let backup = directory.appendingPathComponent(existing.entry.name, isDirectory: existing.entry.directory)
        let backupMeter = TransferMeter(total: original.total) { _ in }
        var keepBackup = false
        defer { if !keepBackup { try? FileManager.default.removeItem(at: directory) } }
        try downloadNode(original, serial: serial, to: backup, meter: backupMeter, verifySize: true)
        let latest = try adb.fileState(at: existing.entry.path, serial: serial)
        guard latest == existing, try remotePlan(existing.entry, serial: serial, requireComplete: true) == original else {
            throw ADBError("\(existing.entry.name) changed before it could be replaced.")
        }
        let restore = try localPlan(backup)
        keepBackup = true
        do {
            try adb.deleteIfUnchanged(existing, serial: serial)
            try uploadNode(plan, serial: serial, to: existing.entry.path, meter: meter)
            keepBackup = false
        } catch {
            if (try? adb.fileState(at: existing.entry.path, serial: serial)) == nil {
                do {
                    try uploadNode(restore, serial: serial, to: existing.entry.path, meter: backupMeter)
                    keepBackup = false
                } catch {
                    // The recovery copy is available even if the device disconnected.
                }
            }
            if keepBackup {
                throw ADBError("\(error.localizedDescription) A recovery copy is on the Mac at \(backup.path).")
            }
            throw error
        }
    }

    private func localExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func availableName(_ name: String, exists: (String) throws -> Bool) throws -> String {
        if try !exists(name) { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for index in 2...10_000 {
            let suffix = ext.isEmpty ? "" : "." + ext
            let candidate = "\(stem) \(index)\(suffix)"
            if try !exists(candidate) { return candidate }
        }
        throw ADBError("No available name for \(name).")
    }

    private func remotePlan(_ entry: Entry, serial: String, requireComplete: Bool = false) throws -> RemotePlan {
        try Task.checkCancellation()
        guard entry.transferable else { throw ADBError("Cannot copy \(entry.name).") }
        let listed = entry.directory ? try adb.list(entry.path, serial: serial, requireComplete: requireComplete) : []
        let transferable = requireComplete ? listed : listed.filter(\.transferable)
        let children = try transferable.sorted { $0.path < $1.path }.map {
            try remotePlan($0, serial: serial, requireComplete: requireComplete)
        }
        return RemotePlan(entry: entry, children: children)
    }

    private func localPlan(_ url: URL) throws -> LocalPlan {
        try Task.checkCancellation()
        guard url.isFileURL else { throw ADBError("Select files stored on this Mac.") }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
            throw ADBError("Cannot copy \(url.lastPathComponent).")
        }
        let directory = values.isDirectory == true
        let children = directory
            ? try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).map(localPlan)
            : []
        return LocalPlan(url: url, directory: directory, size: Int64(values.fileSize ?? 0), children: children)
    }

    private func downloadNode(_ plan: RemotePlan, serial: String, to url: URL, meter: TransferMeter,
                              verifySize: Bool = false) throws {
        try Task.checkCancellation()
        meter.report(plan.entry.name, force: true)
        if plan.entry.directory {
            guard mkdir(url.path, 0o700) == 0 else { throw localError(url) }
            do {
                for child in plan.children {
                    try downloadNode(child, serial: serial,
                                     to: url.appendingPathComponent(child.entry.name, isDirectory: child.entry.directory),
                                     meter: meter, verifySize: verifySize)
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        } else {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw localError(url) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try adb.receive(plan.entry.path, serial: serial, to: handle) { meter.report(plan.entry.name, bytes: $0) }
                if verifySize, try handle.offset() != UInt64(plan.entry.size) {
                    throw ADBError("\(plan.entry.name) changed while being copied to the Mac.")
                }
                try handle.close()
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
        try? FileManager.default.setAttributes([.modificationDate: plan.entry.modified], ofItemAtPath: url.path)
        meter.report(plan.entry.name, force: true)
    }

    private func uploadNode(_ plan: LocalPlan, serial: String, to path: String, meter: TransferMeter) throws {
        try Task.checkCancellation()
        let name = plan.url.lastPathComponent
        meter.report(name, force: true)
        if plan.directory {
            try adb.mkdir(path, serial: serial)
            do {
                for child in plan.children {
                    try uploadNode(child, serial: serial, to: remoteChild(path, child.url.lastPathComponent), meter: meter)
                }
            } catch {
                if let partial = try? adb.fileState(at: path, serial: serial), partial.entry.directory {
                    try? adb.deleteIfUnchanged(partial, serial: serial)
                }
                throw error
            }
        } else {
            let fd = open(plan.url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw localError(plan.url) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try adb.send(handle, size: plan.size, to: path, serial: serial) { meter.report(name, bytes: $0) }
        }
        meter.report(name, force: true)
    }

    private func localError(_ url: URL) -> Error {
        let code = errno
        return ADBError("\(url.lastPathComponent): \(String(cString: strerror(code)))")
    }
}
