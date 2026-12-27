import AppKit
import SwiftUI

struct FileCollection: NSViewRepresentable {
    let model: BrowserModel
    let entries: [Entry]
    let folder: String
    let style: BrowserStyle
    let selection: Set<String>
    let expanded: Set<String>
    let columnFocus: BrowserModel.ColumnFocus?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let collection = FileCollectionView()
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 0
        layout.minimumLineSpacing = 0
        collection.collectionViewLayout = layout
        collection.delegate = context.coordinator
        collection.dataSource = context.coordinator
        collection.controller = context.coordinator
        collection.register(FileCell.self, forItemWithIdentifier: FileCell.identifier)
        collection.registerForDraggedTypes([.fileURL])
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.allowsEmptySelection = true
        collection.backgroundColors = [.controlBackgroundColor]
        collection.autoresizingMask = [.width]
        collection.setAccessibilityLabel("Files")

        let scroll = FileScrollView()
        scroll.controller = context.coordinator
        scroll.registerForDraggedTypes([.fileURL])
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let collection = scroll.documentView as? FileCollectionView else { return }
        context.coordinator.update(self, collection: collection)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelHover()
        if let collection = scroll.documentView as? FileCollectionView {
            for case let cell as FileCell in collection.visibleItems() { cell.cancelPreview() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        var parent: FileCollection
        private var updating = false
        private var wasUpdated = false
        private var selectionAnchor: String?
        private var menuEntries: [Entry] = []
        private weak var menuCollection: NSCollectionView?
        private var hoveredFolder: String?
        private var hoverTimer: Timer?
        private var hoverPoint = NSPoint.zero
        private weak var highlightedCell: FileCell?

        init(_ parent: FileCollection) { self.parent = parent }

        func update(_ new: FileCollection, collection: NSCollectionView) {
            let folderChanged = new.folder != parent.folder
            let layoutChanged = new.style != parent.style || !wasUpdated
            let needsReload = folderChanged || layoutChanged || new.entries != parent.entries || new.expanded != parent.expanded
            let focusChanged = (!wasUpdated || parent.columnFocus != new.columnFocus)
                && new.style == .columns && new.columnFocus?.folder == new.folder
            parent = new
            wasUpdated = true
            updating = true
            defer { updating = false }
            if layoutChanged, let layout = collection.collectionViewLayout as? NSCollectionViewFlowLayout {
                layout.sectionInset = new.style == .icons
                    ? NSEdgeInsets(top: 14, left: 10, bottom: 14, right: 10)
                    : NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
                layout.invalidateLayout()
            }
            if needsReload {
                for case let cell as FileCell in collection.visibleItems() { cell.cancelPreview() }
                collection.reloadData()
            }
            let paths = Set(new.entries.enumerated().compactMap { index, entry in
                new.selection.contains(entry.id) ? IndexPath(item: index, section: 0) : nil
            })
            if collection.selectionIndexPaths != paths { collection.selectionIndexPaths = paths }
            if folderChanged {
                selectionAnchor = nil
                collection.enclosingScrollView?.contentView.scroll(to: .zero)
            }
            if focusChanged {
                DispatchQueue.main.async { [weak collection] in
                    guard let collection else { return }
                    collection.window?.makeFirstResponder(collection)
                }
            }
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.entries.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: FileCell.identifier, for: indexPath)
            if let cell = item as? FileCell, let entry = entry(at: indexPath) {
                let depth = max(0, entry.path.split(separator: "/").count - parent.folder.split(separator: "/").count - 1)
                cell.configure(entry, style: parent.style, row: indexPath.item, depth: depth,
                               expanded: parent.expanded.contains(entry.id), model: parent.model)
                cell.onDisclosure = { [weak self] in self?.parent.model.toggleExpanded(entry.path) }
                cell.onPress = { [weak self, weak collectionView] in
                    guard let self, let collectionView else { return }
                    collectionView.window?.makeFirstResponder(collectionView)
                    collectionView.selectionIndexPaths = [indexPath]
                    let columns = parent.style == .columns
                    parent.model.select([entry], in: parent.folder, followColumn: columns)
                    if !columns { parent.model.open(entry) }
                }
            }
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> NSSize {
            let width = collectionView.enclosingScrollView?.contentSize.width ?? collectionView.bounds.width
            if parent.style == .icons {
                let usable = max(90, width - 20)
                return NSSize(width: floor(usable / max(1, floor(usable / 115))), height: 110)
            }
            return NSSize(width: max(1, floor(width - 8)), height: parent.style == .list ? 32 : 29)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            updateSelection(collectionView)
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            updateSelection(collectionView)
        }

        private func updateSelection(_ collection: NSCollectionView) {
            guard !updating else { return }
            let entries = entries(selectedIn: collection)
            if entries.count == 1 { selectionAnchor = entries.first?.id }
            parent.model.select(entries, in: parent.folder, followColumn: true)
        }

        func selectRange(endingAt indexPath: IndexPath, in collection: NSCollectionView) {
            guard entry(at: indexPath) != nil else { return }
            let selected = collection.selectionIndexPaths.filter { entry(at: $0) != nil }
            let anchor = parent.entries.firstIndex { $0.id == selectionAnchor }
                .map { IndexPath(item: $0, section: 0) }
            let start = (anchor.flatMap { selected.contains($0) ? $0 : nil } ?? selected.min() ?? indexPath).item
            let range = min(start, indexPath.item)...max(start, indexPath.item)
            selectionAnchor = parent.entries[start].id
            updating = true
            collection.selectionIndexPaths = Set(range.map { IndexPath(item: $0, section: 0) })
            updating = false
            parent.model.select(entries(selectedIn: collection), in: parent.folder, followColumn: true)
        }

        func entries(selectedIn collection: NSCollectionView) -> [Entry] {
            collection.selectionIndexPaths.sorted().compactMap(entry(at:))
        }

        func entry(at path: IndexPath) -> Entry? {
            guard path.count == 2, parent.entries.indices.contains(path.item) else { return nil }
            return parent.entries[path.item]
        }

        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                            forRepresentedObjectAt indexPath: IndexPath) {
            (item as? FileCell)?.startPreview()
        }

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                            forRepresentedObjectAt indexPath: IndexPath) {
            (item as? FileCell)?.cancelPreview()
        }

        func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: any NSDraggingInfo,
                            proposedIndexPath proposed: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            guard draggingInfo.draggingPasteboard.canReadObject(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
            if let folder = folderRow(at: draggingInfo.draggingLocation, in: collectionView) {
                proposed.pointee = folder as NSIndexPath
                dropOperation.pointee = .on
            } else {
                dropOperation.pointee = .before
            }
            return trackCollectionDrop(draggingInfo, in: collectionView)
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: any NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            acceptCollectionDrop(draggingInfo, in: collectionView)
        }

        func trackCollectionDrop(_ info: any NSDraggingInfo, in collection: NSCollectionView) -> NSDragOperation {
            guard info.draggingPasteboard.canReadObject(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
                cancelHover()
                return []
            }
            let point = info.draggingDestinationWindow?.convertPoint(toScreen: info.draggingLocation) ?? info.draggingLocation
            let row = folderRow(at: info.draggingLocation, in: collection)
            let spring = parent.model.springDestination(at: point, sequence: info.draggingSequenceNumber)
            trackHover(row: spring == nil ? row : nil, in: collection, point: point, sequence: info.draggingSequenceNumber)
            return .copy
        }

        func acceptCollectionDrop(_ info: any NSDraggingInfo, in collection: NSCollectionView) -> Bool {
            let point = info.draggingDestinationWindow?.convertPoint(toScreen: info.draggingLocation) ?? info.draggingLocation
            let row = folderRow(at: info.draggingLocation, in: collection).flatMap(entry(at:))
            let destination = parent.model.springDestination(at: point, sequence: info.draggingSequenceNumber)
                ?? row?.path ?? parent.folder
            cancelHover()
            let urls = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            parent.model.upload(urls, into: destination)
            return true
        }

        func trackMove(_ items: [RemoteItem], at point: NSPoint, in collection: NSCollectionView, sequence: Int) -> String? {
            guard let window = collection.window else { return nil }
            let row = folderRow(at: window.convertPoint(fromScreen: point), in: collection)
            let spring = parent.model.springDestination(at: point, sequence: sequence)
            let destination = spring ?? row.flatMap(entry(at:))?.path ?? parent.folder
            let canMove = !parent.model.moveCandidates(items, into: destination).isEmpty
            trackHover(row: canMove && spring == nil ? row : nil, in: collection, point: point, sequence: sequence)
            return canMove ? destination : nil
        }

        private func folderRow(at windowPoint: NSPoint, in collection: NSCollectionView) -> IndexPath? {
            let point = collection.convert(windowPoint, from: nil)
            guard let index = collection.indexPathForItem(at: point), entry(at: index)?.directory == true else { return nil }
            return index
        }

        private func trackHover(row: IndexPath?, in collection: NSCollectionView, point: NSPoint, sequence: Int) {
            hoverPoint = point
            let folder = row.flatMap(entry(at:))?.path
            if hoveredFolder != folder {
                cancelHover()
                if let folder {
                    hoveredFolder = folder
                    let timer = Timer(timeInterval: 0.75, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, self.hoveredFolder == folder else { return }
                            self.parent.model.springOpen(folder, at: self.hoverPoint, sequence: sequence)
                        }
                    }
                    hoverTimer = timer
                    RunLoop.main.add(timer, forMode: .common)
                    RunLoop.main.add(timer, forMode: .eventTracking)
                }
            }
            let cell = row.flatMap { collection.item(at: $0) as? FileCell }
            if highlightedCell !== cell {
                highlightedCell?.isDropTarget = false
                highlightedCell = cell
                cell?.isDropTarget = true
            }
        }

        func cancelHover() {
            hoverTimer?.invalidate()
            hoverTimer = nil
            hoveredFolder = nil
            highlightedCell?.isDropTarget = false
            highlightedCell = nil
        }

        func renameSelection(in collection: NSCollectionView) {
            guard collection.selectionIndexPaths.count == 1, let path = collection.selectionIndexPaths.first else { return }
            if let item = collection.item(at: path) as? FileCell {
                item.beginRename()
            } else {
                collection.scrollToItems(at: [path], scrollPosition: .nearestVerticalEdge)
                collection.layoutSubtreeIfNeeded()
                (collection.item(at: path) as? FileCell)?.beginRename()
            }
        }

        func contextMenu(for collection: NSCollectionView, event: NSEvent) -> NSMenu {
            menuCollection = collection
            let point = collection.convert(event.locationInWindow, from: nil)
            if let path = collection.indexPathForItem(at: point) {
                if !collection.selectionIndexPaths.contains(path) {
                    collection.selectionIndexPaths = [path]
                    parent.model.select(entries(selectedIn: collection), in: parent.folder, followColumn: false)
                }
                menuEntries = entries(selectedIn: collection)
            } else {
                menuEntries = []
                parent.model.select([], in: parent.folder, followColumn: false)
            }
            let menu = NSMenu()
            func add(_ name: String, _ action: Selector) {
                let item = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
                item.target = self
            }
            if menuEntries.count == 1 {
                add("Open", #selector(openMenu))
                add("Rename", #selector(renameMenu))
            }
            if menuEntries.contains(where: \.transferable) {
                add("Copy", #selector(copyMenu))
                add("Copy to Mac…", #selector(saveMenu))
            }
            add("Paste", #selector(pasteMenu))
            add("New Folder…", #selector(newFolderMenu))
            if !menuEntries.isEmpty {
                menu.addItem(.separator())
                add("Delete…", #selector(deleteMenu))
            }
            return menu
        }

        @objc private func openMenu() { if let entry = menuEntries.first { parent.model.open(entry) } }
        @objc private func renameMenu() { if let menuCollection { renameSelection(in: menuCollection) } }
        @objc private func copyMenu() { parent.model.copy(menuEntries) }
        @objc private func saveMenu() { parent.model.save(menuEntries) }
        @objc private func pasteMenu() { parent.model.paste(into: parent.folder) }
        @objc private func newFolderMenu() { parent.model.showNewFolder = true }
        @objc private func deleteMenu() { parent.model.confirmDelete(menuEntries) }
    }
}

private final class FileScrollView: NSScrollView {
    weak var controller: FileCollection.Coordinator?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let controller, let collection = documentView as? NSCollectionView else { return [] }
        return controller.trackCollectionDrop(sender, in: collection)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        controller?.cancelHover()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !draggingUpdated(sender).isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let controller, let collection = documentView as? NSCollectionView else { return false }
        return controller.acceptCollectionDrop(sender, in: collection)
    }
}

private final class FileCollectionView: NSCollectionView {
    weak var controller: FileCollection.Coordinator?
    override var acceptsFirstResponder: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        if abs(oldWidth - newSize.width) > 0.5 { collectionViewLayout?.invalidateLayout() }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let clicked = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        if let clicked, let controller, event.modifierFlags.contains(.shift) {
            controller.selectRange(endingAt: clicked, in: self)
            return
        }
        if event.clickCount == 2, let controller, let index = clicked,
           let item = controller.entry(at: index) {
            controller.parent.model.open(item)
            return
        }
        if event.clickCount == 1, let window, let controller, let clicked {
            let keepSelection = selectionIndexPaths.contains(clicked)
                && event.modifierFlags.intersection([.command, .shift]).isEmpty
            let paths = keepSelection ? selectionIndexPaths.sorted() : [clicked]
            let items = controller.parent.model.movableItems(paths.compactMap(controller.entry(at:)))
            if !items.isEmpty {
                FilePointerDrag(window: window, model: controller.parent.model, items: items, mouseDown: event).track()
            }
        }
        super.mouseDown(with: event)
        if let controller, controller.parent.style == .columns, controller.parent.model.selectedFolder != controller.parent.folder,
           let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)), selectionIndexPaths.contains(index) {
            controller.parent.model.select(controller.entries(selectedIn: self), in: controller.parent.folder, followColumn: true)
        }
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        controller?.cancelHover()
        super.draggingExited(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self && (event.keyCode == 36 || event.keyCode == 76)
            && event.modifierFlags.contains(.command),
           let controller, controller.entries(selectedIn: self).count == 1 {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let controller else { super.keyDown(with: event); return }
        let selected = controller.entries(selectedIn: self)
        switch event.keyCode {
        case 36, 76:
            if event.modifierFlags.contains(.command), selected.count == 1, let item = selected.first {
                if item.directory && controller.parent.style == .columns {
                    controller.parent.model.stepColumn(from: controller.parent.folder, selection: selected, right: true)
                } else {
                    controller.parent.model.open(item)
                }
            } else if event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty {
                controller.renameSelection(in: self)
            }
        case 49 where selected.count == 1:
            if let item = selected.first { controller.parent.model.open(item) }
        case 123 where controller.parent.style == .columns, 124 where controller.parent.style == .columns:
            controller.parent.model.stepColumn(from: controller.parent.folder, selection: selected, right: event.keyCode == 124)
        case 51, 117:
            if !selected.isEmpty { controller.parent.model.confirmDelete(selected) }
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { controller?.contextMenu(for: self, event: event) }

    @objc func copy(_ sender: Any?) {
        guard let controller else { return }
        controller.parent.model.copy(controller.entries(selectedIn: self))
    }

    @objc func paste(_ sender: Any?) {
        guard let controller else { return }
        controller.parent.model.paste()
    }
}

@MainActor
private final class FilePointerDrag {
    private weak var window: NSWindow?
    private weak var destination: FileScrollView?
    private let model: BrowserModel
    private let items: [RemoteItem]
    private let start: NSPoint
    private let sequence: Int
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var started = false
    private var moveCursor: NSCursor?
    private var restoreCursorRects = false

    init(window: NSWindow, model: BrowserModel, items: [RemoteItem], mouseDown: NSEvent) {
        self.window = window
        self.model = model
        self.items = items
        self.start = window.convertPoint(toScreen: mouseDown.locationInWindow)
        self.sequence = -mouseDown.eventNumber - 1
    }

    func track() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown, .keyDown]) { [self] event in
            handle(event)
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, window.isVisible, model.serial == items.first?.serial else {
            stop()
            return event
        }
        if event.type == .keyDown, event.keyCode == 53, started {
            stop()
            return nil
        }
        if event.type == .leftMouseDown {
            stop()
            return event
        }
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        if event.type == .leftMouseUp {
            if started && window.frame.contains(point), let folder = trackMove(at: point, in: window) {
                _ = model.moveDraggedItems(items, into: folder)
            }
            stop()
            return event
        }
        guard event.type == .leftMouseDragged,
              started || hypot(point.x - start.x, point.y - start.y) >= 8 else { return event }
        started = true
        if !window.frame.contains(point), let surface = window.contentView {
            stop()
            startFinderDrag(at: point, in: surface, using: event)
        } else {
            _ = trackMove(at: point, in: window)
            showMoveCursor(in: window)
        }
        return nil
    }

    private func showMoveCursor(in window: NSWindow) {
        if let moveCursor {
            moveCursor.set()
            return
        }

        let cursor = makeMoveCursor()
        restoreCursorRects = window.areCursorRectsEnabled
        if restoreCursorRects { window.disableCursorRects() }
        moveCursor = cursor
        cursor.push()
    }

    private func makeMoveCursor() -> NSCursor {
        let arrow = NSCursor.arrow
        let arrowImage = arrow.image
        let icons = items.prefix(3).map { NSWorkspace.shared.icon(for: $0.entry.type ?? .data) }
        let count = items.count > 1 ? NSAttributedString(string: String(items.count), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]) : nil
        let image = NSImage(size: NSSize(width: 76, height: 66), flipped: false) { bounds in
            for (index, icon) in icons.enumerated().reversed() {
                let offset = CGFloat(index * 4)
                icon.draw(in: CGRect(x: 14 + offset, y: 7 + offset, width: 38, height: 38),
                          from: .zero, operation: .sourceOver, fraction: index == 0 ? 0.9 : 0.65)
            }

            if let count {
                let size = count.size()
                let width = max(17, ceil(size.width) + 8)
                let badge = NSRect(x: bounds.maxX - width - 5, y: 31, width: width, height: 17)
                NSColor.systemRed.setFill()
                NSBezierPath(roundedRect: badge, xRadius: 8.5, yRadius: 8.5).fill()
                count.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
            }

            arrowImage.draw(at: NSPoint(x: 0, y: bounds.maxY - arrowImage.size.height),
                            from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: arrow.hotSpot)
    }

    private func trackMove(at point: NSPoint, in window: NSWindow) -> String? {
        let local = window.convertPoint(fromScreen: point)
        let next = window.contentView.flatMap { dropView(in: $0, at: local) }
        if destination !== next {
            destination?.controller?.cancelHover()
            destination = next
        }
        guard let next, let collection = next.documentView as? NSCollectionView else { return nil }
        return next.controller?.trackMove(items, at: point, in: collection, sequence: sequence)
    }

    private func dropView(in view: NSView, at point: NSPoint) -> FileScrollView? {
        guard !view.isHidden else { return nil }
        if let scroll = view as? FileScrollView {
            return scroll.visibleRect.contains(scroll.convert(point, from: nil)) ? scroll : nil
        }
        for child in view.subviews.reversed() {
            if let target = dropView(in: child, at: point) { return target }
        }
        return nil
    }

    private func startFinderDrag(at point: NSPoint, in surface: NSView, using event: NSEvent) {
        guard let window = surface.window else { return }
        let pointer = surface.convert(window.convertPoint(fromScreen: point), from: nil)
        let batch = FinderDropBatch(model: model)
        let writers = items.enumerated().map { index, item in
            let drag = NSDraggingItem(pasteboardWriter: batch.provider(for: item))
            let offset = CGFloat(min(index, 5) * 4)
            let frame = NSRect(x: pointer.x - 26 + offset, y: pointer.y - 26 - offset, width: 52, height: 52)
            drag.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(for: item.entry.type ?? .data))
            return drag
        }
        surface.beginDraggingSession(with: writers, event: event, source: FinderDragSource.shared)
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if moveCursor != nil {
            NSCursor.pop()
            moveCursor = nil
        }
        if restoreCursorRects {
            window?.enableCursorRects()
            restoreCursorRects = false
        }
        destination?.controller?.cancelHover()
        destination = nil
    }
}

@MainActor
private final class FinderDragSource: NSObject, NSDraggingSource {
    static let shared = FinderDragSource()

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

private final class FileCell: NSCollectionViewItem, NSTextFieldDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("FileCell")
    private let content = Tile()
    private var previewRequest: UUID?
    private weak var model: BrowserModel?
    private var entry: Entry?
    var onPress: (() -> Void)? { didSet { content.onPress = onPress } }
    var onDisclosure: (() -> Void)?
    var isDropTarget = false { didSet { content.dropTarget = isDropTarget } }
    private var editing = false

    @objc private func disclose() { onDisclosure?() }

    func beginRename() {
        guard let entry, !editing, let window = view.window else { return }
        editing = true
        content.name.isEditable = true
        content.name.isSelectable = true
        content.name.drawsBackground = true
        content.name.backgroundColor = .textBackgroundColor
        content.name.textColor = .textColor
        guard window.makeFirstResponder(content.name), let editor = content.name.currentEditor() else {
            finishRename(commit: false)
            return
        }
        let base = entry.directory ? entry.name : (entry.name as NSString).deletingPathExtension
        editor.selectedRange = NSRange(location: 0, length: (base as NSString).length)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finishRename(commit: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishRename(commit: false)
            view.window?.makeFirstResponder(view.enclosingScrollView?.documentView)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finishRename(commit: true)
            view.window?.makeFirstResponder(view.enclosingScrollView?.documentView)
            return true
        }
        return false
    }

    private func finishRename(commit: Bool) {
        guard editing, let entry else { return }
        editing = false
        let name = content.name.currentEditor()?.string ?? content.name.stringValue
        content.name.abortEditing()
        content.name.isEditable = false
        content.name.isSelectable = false
        content.name.drawsBackground = false
        content.name.stringValue = entry.name
        content.refreshColors()
        if commit { model?.rename(entry, to: name) }
    }

    override func loadView() { view = content }
    override var isSelected: Bool {
        didSet { content.selected = isSelected }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelPreview()
        finishRename(commit: false)
        entry = nil
        onPress = nil
        onDisclosure = nil
        isDropTarget = false
    }

    func configure(_ entry: Entry, style: BrowserStyle, row: Int, depth: Int, expanded: Bool, model: BrowserModel) {
        cancelPreview()
        self.entry = entry
        self.model = model
        content.style = style
        content.depth = depth
        content.name.delegate = self
        content.disclosure.target = self
        content.disclosure.action = #selector(disclose)
        content.disclosure.isHidden = style != .list || !entry.directory
        content.disclosure.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        content.disclosure.setAccessibilityLabel(expanded ? "Collapse " + entry.name : "Expand " + entry.name)
        content.alternate = style == .list && row % 2 == 1
        content.name.stringValue = entry.name
        content.date.stringValue = entry.modified.formatted(date: .abbreviated, time: .shortened)
        content.size.stringValue = entry.directory ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
        content.kind.stringValue = entry.kind
        content.chevron.isHidden = style != .columns || !entry.directory
        content.icon.image = NSWorkspace.shared.icon(for: entry.type ?? .data)
        content.icon.imageScaling = .scaleProportionallyUpOrDown
        content.toolTip = entry.name
        content.setAccessibilityElement(true)
        content.setAccessibilityRole(.button)
        content.setAccessibilityLabel(entry.name)
        content.needsLayout = true
        content.needsDisplay = true
    }

    func startPreview() {
        guard let entry, previewRequest == nil else { return }
        previewRequest = model?.preview(entry) { [weak self] image in
            guard let self, self.entry == entry, let image else { return }
            content.icon.image = image
        }
    }

    func cancelPreview() {
        if let previewRequest { model?.cancelPreview(previewRequest) }
        previewRequest = nil
    }

    private final class Tile: NSView {
        let icon = NSImageView()
        let name = NSTextField(labelWithString: "")
        let date = NSTextField(labelWithString: "")
        let size = NSTextField(labelWithString: "")
        let kind = NSTextField(labelWithString: "")
        let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)!)
        let disclosure = NSButton()
        var depth = 0
        var style: BrowserStyle = .icons
        var alternate = false
        var dropTarget = false { didSet { needsDisplay = true } }
        var onPress: (() -> Void)?
        var selected = false {
            didSet { refreshColors(); needsDisplay = true }
        }

        func refreshColors() {
            let text: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
            if !name.isEditable { name.textColor = text }
            for field in [date, size, kind] { field.textColor = selected ? text : .secondaryLabelColor }
            chevron.contentTintColor = selected ? text : .tertiaryLabelColor
            disclosure.contentTintColor = selected ? text : .secondaryLabelColor
        }

        init() {
            super.init(frame: .zero)
            disclosure.isBordered = false
            disclosure.imagePosition = .imageOnly
            disclosure.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
            for view in [icon, name, date, size, kind, chevron, disclosure] { addSubview(view) }
            for field in [name, date, size, kind] {
                field.font = .systemFont(ofSize: 12)
                field.lineBreakMode = .byTruncatingMiddle
                field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            for field in [date, size, kind] { field.textColor = .secondaryLabelColor }
            chevron.contentTintColor = .tertiaryLabelColor
            size.alignment = .right
        }

        required init?(coder: NSCoder) { nil }

        override func accessibilityPerformPress() -> Bool {
            guard let onPress else { return false }
            onPress()
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard selected || alternate || dropTarget else { return }
            let rect = bounds.insetBy(dx: style == .icons ? 4 : 0, dy: 1)
            if selected || alternate {
                let color = selected ? NSColor.selectedContentBackgroundColor : NSColor.alternatingContentBackgroundColors[1]
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            if dropTarget {
                NSColor.controlAccentColor.setStroke()
                let border = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
                border.lineWidth = 2
                border.stroke()
            }
        }

        override func layout() {
            super.layout()
            let width = bounds.width
            let middle = bounds.midY
            let iconMode = style == .icons
            date.isHidden = style != .list
            size.isHidden = style != .list
            kind.isHidden = style != .list
            name.alignment = iconMode ? .center : .left
            if iconMode {
                icon.frame = NSRect(x: (width - 63) / 2, y: 33, width: 63, height: 63)
                name.frame = NSRect(x: 8, y: 10, width: max(0, width - 16), height: 17)
            } else {
                let indentation = style == .list ? CGFloat(19 + depth * 15) : 0
                disclosure.frame = NSRect(x: indentation - 15, y: middle - 9, width: 18, height: 18)
                icon.frame = NSRect(x: 8 + indentation, y: middle - 9, width: 18, height: 18)
                let nameWidth = style == .list ? width - 347 - indentation : width - 52
                name.frame = NSRect(x: 34 + indentation, y: middle - 8, width: max(0, nameWidth), height: 16)
                date.frame = NSRect(x: width - 306, y: middle - 8, width: 128, height: 16)
                size.frame = NSRect(x: width - 174, y: middle - 8, width: 67, height: 16)
                kind.frame = NSRect(x: width - 91, y: middle - 8, width: 85, height: 16)
                chevron.frame = NSRect(x: width - 17, y: middle - 6, width: 11, height: 12)
            }
        }
    }
}
