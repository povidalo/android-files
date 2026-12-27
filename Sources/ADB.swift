import Foundation
import Darwin
import UniformTypeIdentifiers

struct ADBError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Device: Identifiable, Hashable {
    let id: String
    var name: String
    var state: String
    var ready: Bool { state == "device" }
}

struct Entry: Identifiable, Hashable, Codable {
    let path: String
    let size: Int64
    let modified: Date
    let mode: UInt32

    var id: String { path }
    var name: String { String(path.split(separator: "/").last ?? "") }
    var directory: Bool { mode & 0xF000 == 0x4000 }
    var regular: Bool { mode & 0xF000 == 0x8000 }
    var transferable: Bool { directory || regular }
    var type: UTType? {
        directory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension)
    }
    var kind: String {
        if directory { return "Folder" }
        if !regular { return "Special file" }
        return type?.localizedDescription ?? "File"
    }
}

struct RemoteItem: Codable, Hashable {
    let serial: String
    let entry: Entry
}

func remoteChild(_ parent: String, _ name: String) -> String {
    parent == "/" ? "/" + name : parent + "/" + name
}

func remoteParent(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
}

private extension Data {
    mutating func appendLE(_ number: UInt32) {
        var value = number.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
    func le(_ offset: Int = 0) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
    var utf8: String { String(decoding: self, as: UTF8.self) }
}

private final class ADBSocket: @unchecked Sendable {
    let fd: Int32

    init() throws {
        let handle = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { throw Self.ioError() }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        var one: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(handle, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(5037).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(handle)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = handle
    }

    deinit { Darwin.close(fd) }

    private static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let result = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw Self.ioError() }
                offset += result
            }
        }
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0 && count <= 16 * 1024 * 1024 else { throw ADBError("Invalid ADB response length.") }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                try Task.checkCancellation()
                let result = Darwin.recv(fd, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
                if result < 0 && errno == EINTR { continue }
                if result == 0 { throw ADBError("ADB closed the connection.") }
                guard result > 0 else { throw Self.ioError() }
                offset += result
            }
        }
        return data
    }

    func request(_ command: String) throws {
        let payload = Data(command.utf8)
        guard payload.count <= 0xffff else { throw ADBError("ADB request is too long.") }
        var frame = Data(String(format: "%04x", payload.count).utf8)
        frame.append(payload)
        try write(frame)
        switch try read(4).utf8 {
        case "OKAY": return
        case "FAIL": throw ADBError(try lengthPrefixed().utf8)
        default: throw ADBError("Unexpected response from the local ADB server.")
        }
    }

    func lengthPrefixed() throws -> Data {
        guard let length = Int(try read(4).utf8, radix: 16) else {
            throw ADBError("Invalid ADB packet.")
        }
        return try read(length)
    }

    func syncFrame(_ command: String, data: Data) throws {
        var frame = Data(command.utf8)
        frame.appendLE(UInt32(data.count))
        frame.append(data)
        try write(frame)
    }
}

final class ADB: Sendable {
    static let storage = "/sdcard"

    static func findExecutable() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        var paths = (env["PATH"] ?? "").split(separator: ":").map {
            URL(fileURLWithPath: NSString(string: String($0)).expandingTildeInPath).appendingPathComponent("adb")
        }
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = env[key], !value.isEmpty {
                paths.append(URL(fileURLWithPath: value).appendingPathComponent("platform-tools/adb"))
            }
        }
        paths += [
            home.appendingPathComponent("Library/Android/sdk/platform-tools/adb"),
            home.appendingPathComponent("Android/Sdk/platform-tools/adb"),
            home.appendingPathComponent(".local/bin/adb"),
            URL(fileURLWithPath: "/opt/homebrew/bin/adb"),
            URL(fileURLWithPath: "/usr/local/bin/adb"),
            URL(fileURLWithPath: "/opt/local/bin/adb"),
            URL(fileURLWithPath: "/usr/bin/adb"),
        ]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static let startupLock = NSLock()

    func ensureServer() throws {
        Self.startupLock.lock()
        defer { Self.startupLock.unlock() }
        // Never invoke the CLI against an existing listener. Some CLI versions replace
        // a running server when their protocol versions differ.
        do {
            _ = try ADBSocket()
            return
        } catch let error as POSIXError where error.code == .ECONNREFUSED {
            guard let executable = Self.findExecutable() else {
                throw ADBError("ADB not found. Install Android SDK Platform Tools and reopen Android Files.")
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["-P", "5037", "start-server"]
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "ADB_SERVER_SOCKET")
            environment.removeValue(forKey: "ANDROID_ADB_SERVER_ADDRESS")
            environment.removeValue(forKey: "ANDROID_ADB_SERVER_PORT")
            process.environment = environment
            let errors = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ADBError("ADB server did not start. \(diagnostics.utf8)")
            }
        }
    }

    func devices(knownNames: [String: String] = [:]) throws -> [Device] {
        try ensureServer()
        let socket = try ADBSocket()
        try socket.request("host:devices-l")
        return try socket.lengthPrefixed().utf8.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { return nil }
            let serial = String(fields[0])
            let state = String(fields[1])
            let modelField = fields.first { $0.hasPrefix("model:") }?.dropFirst(6)
            let fallback = modelField.map { $0.replacingOccurrences(of: "_", with: " ") }
                ?? (serial.hasPrefix("emulator-") ? "Android Emulator" : "Android Device")
            var name = knownNames[serial] ?? fallback
            if state == "device", knownNames[serial] == nil,
               let properties = try? shell(
                "getprop ro.product.model; getprop ro.product.manufacturer; getprop ro.boot.qemu.avd_name",
                serial: serial).utf8 {
                let values = properties.split(separator: "\n", omittingEmptySubsequences: false)
                let model = String(values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let manufacturer = values.count > 1 ? values[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let avd = values.count > 2 ? values[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                if serial.hasPrefix("emulator-"), model.hasPrefix("sdk_"), !avd.isEmpty {
                    name = avd + " (Emulator)"
                } else if !model.isEmpty {
                    name = manufacturer.isEmpty || model.lowercased().hasPrefix(manufacturer.lowercased())
                        ? model : manufacturer + " " + model
                }
            }
            return Device(id: serial, name: name, state: state)
        }
    }

    private func transport(_ serial: String, service: String) throws -> ADBSocket {
        let socket = try ADBSocket()
        try socket.request("host:transport:" + serial)
        try socket.request(service)
        return socket
    }

    @discardableResult
    func shell(_ command: String, serial: String) throws -> Data {
        let socket = try transport(serial, service: "shell,v2,raw:" + command)
        var stdout = Data()
        var stderr = Data()
        while true {
            let header = try socket.read(5)
            let chunk = try socket.read(Int(header.le(1)))
            switch header[0] {
            case 1: stdout.append(chunk)
            case 2: stderr.append(chunk)
            case 3:
                guard chunk.first == 0 else {
                    let message = stderr.utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw ADBError(message.isEmpty ? "The operation failed on Android." : message)
                }
                return stdout
            default: break
            }
        }
    }

    private func quote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func list(_ path: String, serial: String, requireComplete: Bool = false) throws -> [Entry] {
        // Each batch contains NUL-delimited paths, a blank field, then a NUL-delimited
        // block of stat results ordered exactly like the paths. Names may contain newlines.
        let batch = #"printf '%s\0' "$@"; printf '\0'; stat -c '%f %s %Y' -- "$@" || exit; printf '\0'"#
        let output = try shell("cd \(quote(path)) && find . -mindepth 1 -maxdepth 1 -exec sh -c \(quote(batch)) sh {} +", serial: serial)
        let fields = output.split(separator: 0, omittingEmptySubsequences: false)
        var index = 0
        var entries: [Entry] = []
        while index < fields.count - 1 {
            let start = index
            while index < fields.count && !fields[index].isEmpty { index += 1 }
            guard index + 1 < fields.count else { throw ADBError("Incomplete Android directory listing.") }
            let records = fields[index + 1].utf8.split(separator: "\n")
            guard records.count == index - start else { throw ADBError("Incomplete Android file metadata.") }
            for (file, record) in zip(fields[start..<index], records) {
                guard let name = String(data: file.dropFirst(2), encoding: .utf8),
                      let entry = metadata(record, path: remoteChild(path, name)) else {
                    if requireComplete { throw ADBError("Could not read all names and metadata in \(path).") }
                    continue
                }
                entries.append(entry)
            }
            index += 2
        }
        return entries
    }

    private func metadata(_ record: Substring, path: String) -> Entry? {
        let fields = record.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 3, let mode = UInt32(fields[0], radix: 16),
              let size = Int64(fields[1]), let seconds = TimeInterval(fields[2]) else { return nil }
        return Entry(path: path, size: size, modified: Date(timeIntervalSince1970: seconds), mode: mode)
    }

    struct FileState: Equatable {
        let entry: Entry
        let revision: String
    }

    private static let revisionFormat = "'%f %s %Y %d %i %y %z'"

    func fileState(at path: String, serial: String) throws -> FileState? {
        let item = quote(path)
        let revision = try shell("""
        if [ -e \(item) ] || [ -L \(item) ]; then stat -c \(Self.revisionFormat) -- \(item); fi
        """, serial: serial).utf8.trimmingCharacters(in: .newlines)
        guard !revision.isEmpty else { return nil }
        guard let entry = metadata(revision[...], path: path) else {
            throw ADBError("Could not read Android file metadata for \(path).")
        }
        return FileState(entry: entry, revision: revision)
    }

    func deleteIfUnchanged(_ state: FileState, serial: String) throws {
        let item = quote(state.entry.path)
        let remove = state.entry.directory ? "rm -r -- " : "rm -- "
        try shell("""
        if [ "$(stat -c \(Self.revisionFormat) -- \(item))" != \(quote(state.revision)) ]; then
            echo 'The Android item changed before it could be replaced.' >&2; exit 1
        fi
        \(remove)\(item)
        """, serial: serial)
    }

    func mkdir(_ path: String, serial: String) throws {
        try shell("mkdir -- " + quote(path), serial: serial)
    }

    func move(_ source: String, to destination: String, serial: String) throws {
        let from = quote(source)
        let to = quote(destination)
        try shell("""
        if [ -e \(to) ] || [ -L \(to) ]; then
            echo 'An item with that name already exists.' >&2; exit 1
        fi
        mv -nT -- \(from) \(to) || exit
        if [ -e \(from) ] || [ -L \(from) ]; then
            echo 'An item with that name already exists.' >&2; exit 1
        fi
        """, serial: serial)
    }

    func delete(_ item: Entry, serial: String) throws {
        try shell((item.directory ? "rm -r -- " : "rm -- ") + quote(item.path), serial: serial)
    }

    func exists(_ path: String, serial: String) throws -> Bool {
        let escaped = quote(path)
        return try shell("if [ -e \(escaped) ] || [ -L \(escaped) ]; then printf yes; fi", serial: serial).utf8 == "yes"
    }

    func receive(_ path: String, serial: String, to handle: FileHandle, progress: (Int) -> Void) throws {
        let socket = try transport(serial, service: "sync:")
        try socket.syncFrame("RECV", data: syncPath(path))
        while true {
            let id = try socket.read(4).utf8
            let length = Int(try socket.read(4).le())
            switch id {
            case "DONE": return
            case "DATA":
                let data = try socket.read(length)
                try handle.write(contentsOf: data)
                progress(data.count)
            case "FAIL": throw ADBError(try socket.read(length).utf8)
            default: throw ADBError("Unexpected ADB download response.")
            }
        }
    }

    // Shell redirection with noclobber reserves the final name atomically. The
    // raw shell protocol carries file bytes on stdin and returns the exit status.
    func send(_ handle: FileHandle, size: Int64, to path: String, serial: String, progress: (Int) -> Void) throws {
        let destination = quote(path)
        let command = "set -C; exec 3>\(destination) || exit 1; "
            + "if cat >&3 && [ \"$(stat -c %s -- \(destination))\" = \(size) ]; then exit 0; fi; "
            + "rm -f -- \(destination); echo 'File transfer was incomplete.' >&2; exit 1"
        let socket = try transport(serial, service: "shell,v2,raw:" + command)
        // Read status concurrently: cat may exit before reading stdin (e.g. disk full).
        let reader = DispatchGroup()
        let result = UploadStatus()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { reader.leave() }
            do { try result.read(from: socket) } catch { result.error = error }
            Darwin.shutdown(socket.fd, SHUT_WR)
        }
        var sendError: Error?
        do {
            while let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty {
                try socket.write(shellPacket(channel: 0, data: data))
                progress(data.count)
            }
            try socket.write(shellPacket(channel: 4, data: Data()))
        } catch {
            sendError = error
            Darwin.shutdown(socket.fd, SHUT_RDWR)
        }
        reader.wait()
        if let error = result.error { throw error }
        if let sendError { throw sendError }
    }

    private func shellPacket(channel: UInt8, data: Data) -> Data {
        var packet = Data([channel])
        packet.appendLE(UInt32(data.count))
        packet.append(data)
        return packet
    }

    private func syncPath(_ path: String) throws -> Data {
        let data = Data(path.utf8)
        guard data.count <= 1024 else { throw ADBError("The Android path exceeds the ADB sync limit.") }
        return data
    }
}

private final class UploadStatus: @unchecked Sendable {
    // Written by the reader and accessed by the sender only after the group completes.
    var error: Error?

    func read(from socket: ADBSocket) throws {
        var stderr = Data()
        while true {
            let header = try socket.read(5)
            let data = try socket.read(Int(header.le(1)))
            if header[0] == 2 { stderr.append(data) }
            if header[0] == 3 {
                guard data.first == 0 else {
                    let message = stderr.utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw ADBError(message.isEmpty ? "Android could not write the file." : message)
                }
                return
            }
        }
    }
}
