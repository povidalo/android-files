import Foundation

@main
struct SmokeTest {
    static func main() async {
        do {
            try await test()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func test() async throws {
        let adb = ADB()
        guard let executable = ADB.findExecutable() else { throw ADBError("ADB executable not found") }
        print("ADB:", executable.path)
        let devices = try adb.devices()
        guard let device = devices.first(where: { $0.id.hasPrefix("emulator-") && $0.ready }) else {
            throw ADBError("No online emulator: \(devices)")
        }
        print("Device:", device.name, device.id)
        let name = "Android Files Smoke " + UUID().uuidString
        let path = remoteChild(ADB.storage, name)
        let serial = device.id
        let transfers = Transfers(adb: adb)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: local) }
        let source = local.appendingPathComponent("source")
        let destination = local.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let sourceDirectory = source.appendingPathComponent("folder 'тест'")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        let fileName = "copy, кавычка 'file.bin"
        let bytes = Data((0..<2_099_713).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: sourceDirectory.appendingPathComponent(fileName))
        try Data().write(to: sourceDirectory.appendingPathComponent("empty.txt"))

        try adb.mkdir(path, serial: serial)
        defer { _ = try? adb.shell("rm -rf -- '\(path)'", serial: serial) }
        try await transfers.uploadResolvingConflicts([sourceDirectory], to: path, serial: serial, ask: { _ in
            .init(choice: .keepBoth, applyToAll: false)
        }) { _ in }
        let folders = try adb.list(path, serial: serial)
        guard let folder = folders.first, folders.count == 1, folder.directory else {
            throw ADBError("Uploaded folder not found.")
        }
        let files = try adb.list(folder.path, serial: serial)
        guard files.contains(where: { $0.name == fileName && $0.size == bytes.count }),
              files.contains(where: { $0.name == "empty.txt" && $0.size == 0 }) else {
            throw ADBError("Unexpected remote file listing.")
        }
        let localCopies = try transfers.download([RemoteItem(serial: serial, entry: folder)], into: destination) { _ in }
        guard let copy = localCopies.first,
              try Data(contentsOf: copy.appendingPathComponent(fileName)) == bytes,
              try Data(contentsOf: copy.appendingPathComponent("empty.txt")).isEmpty else {
            throw ADBError("Round-trip file mismatch.")
        }
        try await transfers.uploadResolvingConflicts([sourceDirectory], to: path, serial: serial, ask: { _ in
            .init(choice: .keepBoth, applyToAll: false)
        }) { _ in }
        let duplicates = try adb.list(path, serial: serial)
        guard Set(duplicates.map(\.name)) == Set([folder.name, folder.name + " 2"]) else {
            throw ADBError("Duplicate naming failed.")
        }
        guard let file = files.first(where: { $0.name == fileName }) else { throw ADBError("Missing test file.") }
        guard let otherFolder = duplicates.first(where: { $0.id != folder.id }) else { throw ADBError("Missing duplicate folder.") }
        let moved = remoteChild(otherFolder.path, "moved-file.bin")
        try adb.move(file.path, to: moved, serial: serial)
        let moveWorked = try adb.exists(moved, serial: serial) && !adb.exists(file.path, serial: serial)
        guard moveWorked else { throw ADBError("Android move did not place the file at the requested path.") }
        try adb.move(moved, to: file.path, serial: serial)

        let conflict = remoteChild(folder.path, "empty.txt")
        let rejected: Bool
        do {
            try adb.move(file.path, to: conflict, serial: serial)
            rejected = false
        } catch {
            rejected = true
        }
        guard rejected, try adb.exists(file.path, serial: serial), try adb.exists(conflict, serial: serial) else {
            throw ADBError("Android move did not protect the existing file.")
        }

        try await testCopyConflicts(folder: folder, files: files, bytes: bytes, fileName: fileName,
                                    local: destination, serial: serial, transfers: transfers)
        try adb.delete(file, serial: serial)
        guard try !adb.exists(file.path, serial: serial) else { throw ADBError("File deletion failed.") }
        for item in duplicates { try adb.delete(item, serial: serial) }
        try await testUploadConflicts(sourceDirectory: sourceDirectory, folder: path, serial: serial, transfers: transfers)
        guard try adb.list(path, serial: serial).isEmpty else { throw ADBError("Directory deletion failed.") }
        guard TransferProgress.timeLeft(80) == "1 min 20 s left",
              TransferProgress.timeLeft(3600) == "1 h 0 s left",
              TransferProgress.timeLeft(0) == "0 s left" else { throw ADBError("Invalid ETA formatting.") }
        print("Passed: mkdir, listing, binary and empty file round trip, duplicate naming, moves, conflicts in both directions, rollback, deletion and ETA.")
    }

    private static func testUploadConflicts(sourceDirectory: URL, folder: String, serial: String,
                                            transfers: Transfers) async throws {
        let adb = transfers.adb
        let remoteFolder = remoteChild(folder, sourceDirectory.lastPathComponent)
        let marker = sourceDirectory.appendingPathComponent("empty.txt")
        let contents = Data("replacement".utf8)
        let remoteMarker = remoteChild(remoteFolder, marker.lastPathComponent)
        let remoteOnly = remoteChild(remoteFolder, "Android only")
        try adb.mkdir(remoteFolder, serial: serial)
        try adb.mkdir(remoteOnly, serial: serial)
        try await transfers.uploadResolvingConflicts([marker], to: remoteFolder, serial: serial, ask: { _ in
            .init(choice: .cancel, applyToAll: false)
        }) { _ in }
        try contents.write(to: marker)

        try await transfers.uploadResolvingConflicts([sourceDirectory], to: folder, serial: serial, ask: { conflict in
            .init(choice: conflict.kind.canMerge ? .merge : .replace, applyToAll: true)
        }) { _ in }
        guard try adb.shell("cat -- '\(remoteMarker.replacingOccurrences(of: "'", with: "'\\''"))'", serial: serial) == contents,
              try adb.exists(remoteOnly, serial: serial) else {
            throw ADBError("Android merge did not replace the matching file and keep the unrelated folder.")
        }

        do {
            try await transfers.uploadResolvingConflicts([marker], to: remoteFolder, serial: serial, ask: { _ in
                .init(choice: .cancel, applyToAll: false)
            }) { _ in }
            throw ADBError("Cancel Copy did not cancel the Android transfer.")
        } catch is CancellationError {}
        guard try !adb.exists(remoteChild(remoteFolder, "empty 2.txt"), serial: serial) else {
            throw ADBError("An Android copy was created after cancellation.")
        }

        let uploadFailed: Bool
        do {
            try await transfers.uploadResolvingConflicts([marker], to: remoteFolder, serial: serial, ask: { _ in
                // Change the byte count after the incoming file has been planned.
                try? Data("changed after confirmation".utf8).write(to: marker)
                return .init(choice: .replace, applyToAll: false)
            }) { _ in }
            uploadFailed = false
        } catch {
            uploadFailed = true
        }
        let escapedMarker = "'" + remoteMarker.replacingOccurrences(of: "'", with: "'\\''") + "'"
        guard uploadFailed, try adb.shell("cat -- " + escapedMarker, serial: serial) == contents else {
            throw ADBError("A failed Android replacement did not restore the original.")
        }

        try await transfers.uploadResolvingConflicts([sourceDirectory], to: folder, serial: serial, ask: { _ in
            .init(choice: .replace, applyToAll: false)
        }) { _ in }
        guard try !adb.exists(remoteOnly, serial: serial) else {
            throw ADBError("The Android folder was merged instead of replaced.")
        }
        let items = try adb.list(folder, serial: serial)
        for item in items { try adb.delete(item, serial: serial) }
    }

    private static func testCopyConflicts(folder: Entry, files: [Entry], bytes: Data, fileName: String,
                                          local: URL, serial: String, transfers: Transfers) async throws {
        let copy = local.appendingPathComponent(folder.name)
        let file = copy.appendingPathComponent(fileName)
        let macOnly = copy.appendingPathComponent("Mac only.txt")
        let marker = Data("Mac".utf8)
        try marker.write(to: macOnly)
        try marker.write(to: file)
        let items = [RemoteItem(serial: serial, entry: folder)]
        try await transfers.downloadResolvingConflicts(items, into: local, ask: { conflict in
            .init(choice: conflict.kind.canMerge ? .merge : .replace, applyToAll: true)
        }) { _ in }
        guard try Data(contentsOf: macOnly) == marker, try Data(contentsOf: file) == bytes else {
            throw ADBError("Merge did not preserve the unrelated file and replace the conflicting file.")
        }

        let prompts = PromptCount()
        let children = files.map { RemoteItem(serial: serial, entry: $0) }
        try marker.write(to: file)
        try await transfers.downloadResolvingConflicts(children, into: copy, ask: { _ in
            await prompts.increment()
            return .init(choice: .skip, applyToAll: true)
        }) { _ in }
        guard await prompts.count == 1, try Data(contentsOf: file) == marker else {
            throw ADBError("Skip All did not preserve existing files.")
        }

        try await transfers.downloadResolvingConflicts(items, into: local, ask: { _ in
            .init(choice: .keepBoth, applyToAll: false)
        }) { _ in }
        let otherCopy = local.appendingPathComponent(folder.name + " 2")
        guard try Data(contentsOf: otherCopy.appendingPathComponent(fileName)) == bytes,
              try Data(contentsOf: file) == marker else { throw ADBError("Keep Both did not preserve both copies.") }

        try await transfers.downloadResolvingConflicts(items, into: local, ask: { _ in
            .init(choice: .replace, applyToAll: false)
        }) { _ in }
        guard !FileManager.default.fileExists(atPath: macOnly.path), try Data(contentsOf: file) == bytes else {
            throw ADBError("Replace did not replace the entire folder.")
        }
    }
}

private actor PromptCount {
    private(set) var count = 0
    func increment() { count += 1 }
}
