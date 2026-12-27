import AppKit
import AVFoundation
import ImageIO
import Combine
import QuickLookThumbnailing
import UniformTypeIdentifiers

enum BrowserStyle: String, CaseIterable, Identifiable {
    case icons, list, columns
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .icons: "square.grid.2x2"
        case .list: "list.bullet"
        case .columns: "rectangle.split.3x1"
        }
    }
}

enum SortField: String, CaseIterable {
    case name = "Name", date = "Date Modified", size = "Size", kind = "Kind"
}

@MainActor
final class BrowserModel: ObservableObject {
    static let remotePasteboardType = NSPasteboard.PasteboardType("app.androidfiles.remote-items")
    let adb = ADB()
    lazy var transfers = Transfers(adb: adb)
    private let thumbnails = Thumbnails()
    @Published var devices: [Device] = []
    @Published var serial: String?
    @Published var path = ADB.storage
    @Published var folders: [String: [Entry]] = [:]
    @Published var folderErrors: [String: String] = [:]
    @Published var serverError: String?
    @Published var operationError: String?
    @Published var style: BrowserStyle = .icons
    @Published private(set) var expandedFolders: Set<String> = []
    @Published private(set) var columnFocus: ColumnFocus?
    @Published private(set) var savingToMac = false
    private var uploadJob: Task<Void, Never>?
    private var conflictDialog: Task<CopyConflict.Resolution, Never>?
    private var spring: (sequence: Int, point: NSPoint, folder: String)?
    @Published var sort = SortField.name
    @Published var ascending = true
    @Published var query = ""
    @Published var selectedIDs: Set<String> = []
    @Published var selectedFolder: String?
    @Published var jobs: [UUID: Job] = [:]
    @Published var showNewFolder = false
    @Published var newFolderName = ""
    @Published var pendingDeletion: [RemoteItem] = []
    @Published var history: [String] = [ADB.storage]
    @Published var historyIndex = 0

    private var loads: [String: Task<Void, Never>] = [:]
    private var polling = false
    private var rememberedNames: [String: String] = [:]
    private var didPruneCache = false

    struct ColumnFocus: Equatable {
        let folder: String
        let request = UUID()
    }

    struct Job: Identifiable {
        let id: UUID
        let date = Date()
        let title: String
        var progress: TransferProgress?
    }

    var device: Device? { devices.first { $0.id == serial } }
    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex + 1 < history.count }
    var selected: [Entry] {
        guard let selectedFolder else { return [] }
        return visibleEntries(in: selectedFolder, style: style).filter { selectedIDs.contains($0.id) }
    }
    var activeFolder: String {
        if style == .columns && selectedIDs == [path] { return path }
        return selectedFolder ?? path
    }
    var columns: [String] {
        let root = path == ADB.storage || path.hasPrefix(ADB.storage + "/") ? ADB.storage : "/"
        var result = [path]
        while let last = result.last, last != root { result.append(remoteParent(last)) }
        return result.reversed()
    }

    func pollDevices() async {
        guard !polling else { return }
        polling = true
        defer { polling = false }
        if !didPruneCache {
            didPruneCache = true
            Task.detached(priority: .background) { Transfers.pruneCache() }
        }
        while !Task.isCancelled {
            let client = adb
            let names = rememberedNames
            do {
                let found = try await Task.detached(priority: .utility) { try client.devices(knownNames: names) }.value
                if Task.isCancelled { break }
                let previouslyReady = device?.ready == true
                devices = found
                serverError = nil
                rememberedNames = Dictionary(uniqueKeysWithValues: found.filter(\.ready).map { ($0.id, $0.name) })
                if serial == nil || device == nil {
                    selectDevice(found.first(where: \.ready)?.id ?? found.first?.id)
                } else if device?.ready == true && !previouslyReady {
                    refresh()
                }
            } catch {
                serverError = error.localizedDescription
                devices = []
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func selectDevice(_ id: String?) {
        guard serial != id else { return }
        for load in loads.values { load.cancel() }
        loads.removeAll()
        expandedFolders.removeAll()
        columnFocus = nil
        folders.removeAll()
        folderErrors.removeAll()
        serial = id
        query = ""
        history = [ADB.storage]
        historyIndex = 0
        changePath(ADB.storage)
    }

    func entries(in folder: String) -> [Entry] {
        let entries = folders[folder] ?? []
        let filtered = folder == path && !query.isEmpty
            ? entries.filter { $0.name.localizedStandardContains(query) }
            : entries
        return filtered.sorted { lhs, rhs in
            if lhs.directory != rhs.directory { return lhs.directory }
            let order: ComparisonResult
            switch sort {
            case .name: order = lhs.name.localizedStandardCompare(rhs.name)
            case .date: order = lhs.modified.compare(rhs.modified)
            case .size: order = lhs.size == rhs.size ? .orderedSame : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
            case .kind: order = lhs.kind.localizedStandardCompare(rhs.kind)
            }
            if order == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    func visibleEntries(in folder: String, style: BrowserStyle) -> [Entry] {
        let children = entries(in: folder)
        guard style == .list else { return children }
        return children.flatMap { entry in
            var rows = [entry]
            if entry.directory && expandedFolders.contains(entry.path) {
                rows += visibleEntries(in: entry.path, style: .list)
            }
            return rows
        }
    }

    func toggleExpanded(_ folder: String) {
        if expandedFolders.remove(folder) != nil {
            selectedIDs = selectedIDs.filter { !$0.hasPrefix(folder + "/") }
        } else {
            expandedFolders.insert(folder)
            load(folder, force: true)
        }
    }

    func load(_ folder: String, force: Bool = false) {
        guard let device, device.ready else { return }
        if !force && (loads[folder] != nil || folders[folder] != nil || folderErrors[folder] != nil) { return }
        loads[folder]?.cancel()
        let client = adb
        loads[folder] = Task {
            let worker = Task.detached(priority: .userInitiated) { try client.list(folder, serial: device.id) }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard !Task.isCancelled, serial == device.id else { return }
            loads[folder] = nil
            switch result {
            case .success(let entries):
                folders[folder] = entries
                folderErrors[folder] = nil
            case .failure(let error):
                folders[folder] = nil
                folderErrors[folder] = error.localizedDescription
            }
        }
    }

    func refresh() {
        load(path, force: true)
        if style == .list {
            for entry in visibleEntries(in: path, style: .list) where expandedFolders.contains(entry.path) {
                load(entry.path, force: true)
            }
        }
    }

    func navigate(_ destination: String, preserveSelection: Bool = false) {
        guard path != destination else { return }
        history = Array(history.prefix(historyIndex + 1))
        history.append(destination)
        historyIndex = history.count - 1
        changePath(destination, preserveSelection: preserveSelection)
    }

    func step(_ delta: Int) {
        let next = historyIndex + delta
        guard history.indices.contains(next) else { return }
        historyIndex = next
        changePath(history[next])
    }

    private func changePath(_ destination: String, preserveSelection: Bool = false) {
        path = destination
        query = ""
        if !preserveSelection {
            selectedIDs = []
            selectedFolder = nil
        }
        load(destination, force: true)
    }

    func select(_ entries: [Entry], in folder: String, followColumn: Bool) {
        selectedFolder = folder
        selectedIDs = Set(entries.map(\.id))
        if followColumn && style == .columns {
            let child = entries.count == 1 && entries.first?.directory == true ? entries.first?.path : nil
            navigate(child ?? folder, preserveSelection: true)
        }
    }

    func stepColumn(from folder: String, selection: [Entry], right: Bool) {
        guard style == .columns else { return }
        if right {
            guard selection.count == 1, let directory = selection.first, directory.directory else { return }
            navigate(directory.path, preserveSelection: true)
            let first = entries(in: directory.path).first
            select(first.map { [$0] } ?? [], in: directory.path, followColumn: true)
            columnFocus = ColumnFocus(folder: directory.path)
        } else {
            guard let index = columns.firstIndex(of: folder), index > 0 else { return }
            let previous = columns[index - 1]
            let directory = entries(in: previous).first { $0.path == folder }
            navigate(folder, preserveSelection: true)
            select(directory.map { [$0] } ?? [], in: previous, followColumn: false)
            columnFocus = ColumnFocus(folder: previous)
        }
    }

    func setStyle(_ newStyle: BrowserStyle) {
        if newStyle != style {
            selectedIDs = []
            selectedFolder = nil
        }
        style = newStyle
    }

    func open(_ item: Entry) {
        if item.directory {
            navigate(item.path)
        } else if item.regular, let serial {
            stage([RemoteItem(serial: serial, entry: item)], title: "Opening file") { urls in
                if let url = urls.first, !NSWorkspace.shared.open(url) {
                    self.operationError = "No application could open \(item.name)."
                }
            }
        }
    }

    func copy(_ entries: [Entry]) {
        guard let serial else { return }
        let items = topLevel(entries.filter(\.transferable)).map { RemoteItem(serial: serial, entry: $0) }
        guard !items.isEmpty, let data = try? JSONEncoder().encode(items) else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(data, forType: Self.remotePasteboardType)
        let change = board.changeCount
        stage(items, title: "Preparing Finder clipboard") { urls in
            guard board.changeCount == change else { return }
            let pasteboardItems = urls.enumerated().map { index, url in
                let item = NSPasteboardItem()
                item.setString(url.absoluteString, forType: .fileURL)
                if index == 0 { item.setData(data, forType: Self.remotePasteboardType) }
                return item
            }
            board.clearContents()
            board.writeObjects(pasteboardItems)
        }
    }

    func paste(into folder: String? = nil) {
        let destination = folder ?? activeFolder
        let board = NSPasteboard.general
        if let data = board.data(forType: Self.remotePasteboardType),
           let items = try? JSONDecoder().decode([RemoteItem].self, from: data), !items.isEmpty {
            guard let serial, device?.ready == true else { return }
            if items.contains(where: {
                $0.serial == serial && $0.entry.directory
                    && (destination == $0.entry.path || destination.hasPrefix($0.entry.path + "/"))
            }) {
                operationError = "A folder cannot be copied into itself."
                return
            }
            stage(items, title: "Reading Android files") { urls in
                self.upload(urls, into: destination, serial: serial)
            }
            return
        }
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        upload(urls, into: destination)
    }

    func upload(_ urls: [URL], into folder: String, serial target: String? = nil) {
        guard !urls.isEmpty, let serial = target ?? serial, devices.contains(where: { $0.id == serial && $0.ready }) else { return }
        let service = transfers
        let previous = uploadJob
        let changed = {
            guard self.serial == serial else { return }
            self.load(folder, force: true)
            let prefix = folder == "/" ? "/" : folder + "/"
            for child in Array(self.folders.keys) where child != folder && child.hasPrefix(prefix) {
                if self.expandedFolders.contains(child) || self.columns.contains(child) {
                    self.load(child, force: true)
                } else {
                    self.folders[child] = nil
                    self.folderErrors[child] = nil
                    self.loads.removeValue(forKey: child)?.cancel()
                }
            }
        }
        uploadJob = perform("Copying to Android", action: { update in
            await previous?.value
            try await service.uploadResolvingConflicts(urls, to: folder, serial: serial, ask: { conflict in
                await self.askAboutConflict(conflict)
            }, update: update)
        }, completion: { _ in changed() }, failure: { _ in changed() })
    }

    func save(_ entries: [Entry]) {
        guard let serial, !savingToMac else { return }
        let items = topLevel(entries.filter(\.transferable)).map { RemoteItem(serial: serial, entry: $0) }
        guard !items.isEmpty else { return }
        savingToMac = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Copy Here"
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                self.savingToMac = false
                return
            }
            let service = self.transfers
            self.perform("Copying to Mac", action: { update in
                try await service.downloadResolvingConflicts(items, into: url, ask: { conflict in
                    await self.askAboutConflict(conflict)
                }, update: update)
            }, completion: { _ in
                self.savingToMac = false
            }, failure: { _ in
                self.savingToMac = false
            })
        }
    }

    fileprivate func askAboutConflict(_ conflict: CopyConflict) async -> CopyConflict.Resolution {
        let previous = conflictDialog
        let dialog = Task {
            _ = await previous?.value
            return await Self.presentConflict(conflict)
        }
        conflictDialog = dialog
        return await dialog.value
    }

    private static func presentConflict(_ conflict: CopyConflict) async -> CopyConflict.Resolution {
        let alert = NSAlert()
        alert.messageText = "“\(conflict.name)” already exists"
        let location = "Destination: \(conflict.folder)"
        if conflict.kind.canMerge {
            alert.informativeText = location + "\n\nMerge combines the folder contents. Replace removes the existing folder and its contents."
        } else {
            alert.informativeText = location
        }
        var choices: [(String, CopyConflict.Choice)] = []
        if conflict.kind.canMerge { choices.append(("Merge", .merge)) }
        if conflict.kind.canReplace { choices.append(("Replace", .replace)) }
        choices += [("Keep Both", .keepBoth), ("Skip", .skip), ("Cancel Copy", .cancel)]
        for (title, choice) in choices {
            let button = alert.addButton(withTitle: title)
            button.hasDestructiveAction = choice == .replace
            button.keyEquivalent = choice == .cancel ? "\u{1b}" : (choice == .keepBoth ? "\r" : "")
        }
        let apply = NSButton(checkboxWithTitle: "Apply to all conflicts of this type", target: nil, action: nil)
        apply.sizeToFit()
        alert.accessoryView = apply
        let response: NSApplication.ModalResponse
        let window = NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        NSApp.activate()
        if let window, window.attachedSheet == nil {
            window.makeKeyAndOrderFront(nil)
            response = await alert.beginSheetModal(for: window)
        } else {
            alert.window.orderFrontRegardless()
            response = alert.runModal()
        }
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let choice = choices.indices.contains(index) ? choices[index].1 : .cancel
        return CopyConflict.Resolution(choice: choice, applyToAll: apply.state == .on)
    }

    func springDestination(at point: NSPoint, sequence: Int) -> String? {
        guard let spring, spring.sequence == sequence else { return nil }
        if hypot(point.x - spring.point.x, point.y - spring.point.y) < 9 { return spring.folder }
        self.spring = nil
        return nil
    }

    func springOpen(_ folder: String, at point: NSPoint, sequence: Int) {
        spring = (sequence, point, folder)
        navigate(folder)
    }

    func movableItems(_ entries: [Entry]) -> [RemoteItem] {
        guard let serial else { return [] }
        return topLevel(entries.filter(\.transferable)).map { RemoteItem(serial: serial, entry: $0) }
    }

    func moveCandidates(_ items: [RemoteItem], into destination: String) -> [RemoteItem] {
        guard let serial, items.allSatisfy({ item in
            let source = item.entry.path
            return item.serial == serial && source != destination && !destination.hasPrefix(source + "/")
        }) else { return [] }
        return items.filter { remoteParent($0.entry.path) != destination }
    }

    func moveDraggedItems(_ candidates: [RemoteItem], into destination: String) -> Bool {
        let items = moveCandidates(candidates, into: destination)
        guard !items.isEmpty, let serial else { return false }
        let client = adb
        perform("Moving on Android", action: { _ in
            var failures: [String] = []
            for item in items {
                do {
                    try client.move(item.entry.path, to: remoteChild(destination, item.entry.name), serial: serial)
                } catch {
                    failures.append("\(item.entry.name): \(error.localizedDescription)")
                }
            }
            return failures
        }, completion: { failures in
            if self.serial == serial {
                for folder in Set(items.map { remoteParent($0.entry.path) } + [destination]) {
                    self.load(folder, force: true)
                }
            }
            if !failures.isEmpty { self.operationError = failures.joined(separator: "\n") }
        })
        return true
    }

    private func topLevel(_ entries: [Entry]) -> [Entry] {
        let paths = Set(entries.filter(\.directory).map(\.path))
        return entries.filter { entry in
            var parent = remoteParent(entry.path)
            while parent != "/" {
                if paths.contains(parent) { return false }
                parent = remoteParent(parent)
            }
            return true
        }
    }

    func rename(_ entry: Entry, to name: String) {
        guard name != entry.name, let serial else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            operationError = "Enter a valid file name."
            return
        }
        let parent = remoteParent(entry.path)
        let destination = remoteChild(parent, name)
        let client = adb
        perform("Renaming on Android", action: { _ in
            try client.move(entry.path, to: destination, serial: serial)
        }, completion: { _ in
            guard self.serial == serial else { return }
            if self.selectedIDs.contains(entry.id) {
                self.selectedIDs.remove(entry.id)
                self.selectedIDs.insert(destination)
            }
            if entry.directory {
                func renamed(_ path: String) -> String {
                    guard path == entry.path || path.hasPrefix(entry.path + "/") else { return path }
                    return destination + path.dropFirst(entry.path.count)
                }
                self.expandedFolders = Set(self.expandedFolders.map(renamed))
                self.history = self.history.map(renamed)
                let updated = renamed(self.path)
                if self.path != updated { self.changePath(updated, preserveSelection: true) }
                if self.expandedFolders.contains(destination) { self.load(destination, force: true) }
            }
            self.load(parent, force: true)
        })
    }

    private func stage(_ items: [RemoteItem], title: String, completion: @escaping ([URL]) -> Void,
                       failure: ((Error) -> Void)? = nil) {
        let service = transfers
        perform(title, action: { update in
            let folder = try Transfers.cacheFolder()
            do {
                return try service.download(items, into: folder, update: update)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }, completion: completion, failure: failure)
    }

    func newFolder(_ name: String) {
        guard let serial, device?.ready == true else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            operationError = "Enter a valid folder name."
            return
        }
        let folder = activeFolder
        let client = adb
        perform("Creating folder", action: { _ in
            try client.mkdir(remoteChild(folder, name), serial: serial)
        }, completion: { _ in
            if self.serial == serial { self.load(folder, force: true) }
        })
    }

    func confirmDelete(_ entries: [Entry]) {
        guard let serial else { return }
        pendingDeletion = topLevel(entries).map { RemoteItem(serial: serial, entry: $0) }
    }

    func delete(_ items: [RemoteItem]) {
        let client = adb
        perform("Deleting from Android", action: { _ in
            var failures: [String] = []
            for item in items {
                do { try client.delete(item.entry, serial: item.serial) }
                catch { failures.append("\(item.entry.name): \(error.localizedDescription)") }
            }
            return failures
        }, completion: { failures in
            let relevant = items.filter { $0.serial == self.serial }
            if let removed = relevant.first(where: {
                self.path == $0.entry.path || self.path.hasPrefix($0.entry.path + "/")
            }) {
                self.navigate(remoteParent(removed.entry.path))
            }
            for folder in Set(relevant.map { remoteParent($0.entry.path) }) { self.load(folder, force: true) }
            self.selectedIDs.subtract(relevant.map { $0.entry.id })
            if !failures.isEmpty { self.operationError = failures.joined(separator: "\n") }
        })
    }

    fileprivate func writeFinderPromise(_ item: RemoteItem, to destination: URL, batch: FinderDropBatch,
                                               finish: @escaping (Error?) -> Void) async {
        let service = transfers
        await perform("Copying to Finder", action: { update in
            try await service.downloadResolvingPromise(item, at: destination,
                                                      ask: { conflict in await batch.resolve(conflict) }, update: update)
        }, completion: { output in
            // Finder can reserve a different name when the original exists. If
            // the user chose another outcome, release that unused reservation.
            let promisedPath = destination.standardizedFileURL.path
            finish(output?.standardizedFileURL.path == promisedPath ? nil : CocoaError(.userCancelled))
        }, failure: { error in
            finish(error is CancellationError ? CocoaError(.userCancelled) : error)
        }).value
    }

    @discardableResult
    private func perform<Value: Sendable>(
        _ title: String,
        action: @escaping @Sendable (@escaping @Sendable (TransferProgress) -> Void) async throws -> Value,
        completion: @escaping (Value) -> Void,
        failure: ((Error) -> Void)? = nil
    ) -> Task<Void, Never> {
        let id = UUID()
        jobs[id] = Job(id: id, title: title)
        return Task { [self] in
            let result = await Task.detached(priority: .utility) { [weak self] in
                try await action { [weak self] progress in
                    Task { @MainActor in self?.jobs[id]?.progress = progress }
                }
            }.result
            jobs[id] = nil
            switch result {
            case .success(let value): completion(value)
            case .failure(let error):
                failure?(error)
                if !(error is CancellationError) { operationError = error.localizedDescription }
            }
        }
    }

    func preview(_ entry: Entry, completion: @escaping (NSImage?) -> Void) -> UUID? {
        guard let serial, entry.regular, let type = entry.type,
              type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
        return thumbnails.request(RemoteItem(serial: serial, entry: entry), adb: adb, completion: completion)
    }

    func cancelPreview(_ request: UUID) { thumbnails.cancel(request) }
}

@MainActor
final class FinderDropBatch {
    private let model: BrowserModel
    private var lastCopy: Task<Void, Never>?
    private var choices: [CopyConflict.Kind: CopyConflict.Choice] = [:]
    private var cancelled = false

    init(model: BrowserModel) { self.model = model }

    func provider(for item: RemoteItem) -> NSFilePromiseProvider {
        let delegate = FinderPromise(batch: self, item: item)
        let type = item.entry.directory ? UTType.folder : (item.entry.type ?? .data)
        let identifier = type.conforms(to: .data) || type.conforms(to: .directory) ? type.identifier : UTType.data.identifier
        let provider = NSFilePromiseProvider(fileType: identifier, delegate: delegate)
        provider.userInfo = delegate
        return provider
    }

    fileprivate func enqueue(_ item: RemoteItem, at destination: URL, finish: @escaping (Error?) -> Void) {
        let previous = lastCopy
        lastCopy = Task {
            await previous?.value
            guard !cancelled else { finish(CocoaError(.userCancelled)); return }
            await model.writeFinderPromise(item, to: destination, batch: self, finish: finish)
        }
    }

    fileprivate func resolve(_ conflict: CopyConflict) async -> CopyConflict.Resolution {
        if let choice = choices[conflict.kind] {
            return .init(choice: choice, applyToAll: true)
        }
        let resolution = await model.askAboutConflict(conflict)
        if resolution.choice == .cancel { cancelled = true }
        if resolution.applyToAll { choices[conflict.kind] = resolution.choice }
        return resolution
    }
}

private final class FinderPromise: NSObject, NSFilePromiseProviderDelegate {
    private let batch: FinderDropBatch
    private let item: RemoteItem

    init(batch: FinderDropBatch, item: RemoteItem) {
        self.batch = batch
        self.item = item
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.entry.name
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor in batch.enqueue(item, at: url, finish: completionHandler) }
    }
}

@MainActor
private final class Thumbnails {
    struct Request {
        let id: UUID
        let item: RemoteItem
        let adb: ADB
        let completion: (NSImage?) -> Void
    }

    private let cache = NSCache<NSString, NSImage>()
    private var failures: Set<RemoteItem> = []
    private var pending: [Request] = []
    private var active: [UUID: Task<Void, Never>] = [:]

    init() {
        cache.countLimit = 200
        cache.totalCostLimit = 48 * 1024 * 1024
    }

    func request(_ item: RemoteItem, adb: ADB, completion: @escaping (NSImage?) -> Void) -> UUID? {
        if let image = cache.object(forKey: key(item)) {
            completion(image)
            return nil
        }
        guard !failures.contains(item) else { return nil }
        let request = Request(id: UUID(), item: item, adb: adb, completion: completion)
        pending.append(request)
        run()
        return request.id
    }

    func cancel(_ id: UUID) {
        pending.removeAll { $0.id == id }
        active[id]?.cancel()
    }

    private func key(_ item: RemoteItem) -> NSString {
        "\(item.serial)\0\(item.entry.path)\0\(item.entry.modified.timeIntervalSince1970)\0\(item.entry.size)" as NSString
    }

    private func run() {
        while active.count < 2, !pending.isEmpty {
            let request = pending.removeFirst()
            let item = request.item
            let cacheKey = key(item)
            if let image = cache.object(forKey: cacheKey) {
                request.completion(image)
                continue
            }
            active[request.id] = Task {
                let adb = request.adb
                let worker = Task.detached(priority: .background) { try await Self.render(item, adb: adb) }
                let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
                active[request.id] = nil
                if !Task.isCancelled {
                    switch result {
                    case .success(let image):
                        let nsImage = NSImage(cgImage: image, size: .zero)
                        cache.setObject(nsImage, forKey: cacheKey, cost: image.bytesPerRow * image.height)
                        request.completion(nsImage)
                    case .failure:
                        if failures.count >= 1_000 { failures.removeAll() }
                        failures.insert(item)
                        request.completion(nil)
                    }
                }
                run()
            }
        }
    }

    nonisolated static func render(_ item: RemoteItem, adb: ADB) async throws -> CGImage {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let service = Transfers(adb: adb)
        let url = folder.appendingPathComponent(item.entry.name)
        try service.download(item, to: url) { _ in }
        try Task.checkCancellation()
        if item.entry.type?.conforms(to: .image) == true,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 384,
           ] as CFDictionary) {
            return image
        }
        if item.entry.type?.conforms(to: .movie) == true {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 384, height: 384)
            let frame = try? await withTaskCancellationHandler {
                try await generator.image(at: .zero).image
            } onCancel: { generator.cancelAllCGImageGeneration() }
            if let frame { return frame }
        }
        try Task.checkCancellation()
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 192, height: 192),
                                                   scale: 2, representationTypes: .thumbnail)
        let representation = try await withTaskCancellationHandler {
            try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
        return representation.cgImage
    }
}
