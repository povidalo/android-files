import AppKit
import SwiftUI

@main
struct AndroidFilesApp: App {
    @StateObject private var model = BrowserModel()

    var body: some Scene {
        Window("Android Files", id: "browser") {
            BrowserWindow(model: model)
                .frame(minWidth: 790, minHeight: 470)
        }
        .defaultSize(width: 1050, height: 690)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Folder…") { model.showNewFolder = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.device?.ready != true)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                    .keyboardShortcut("x")
                Button("Copy") {
                    if !NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) { model.copy(model.selected) }
                }
                .keyboardShortcut("c")
                Button("Paste") {
                    if !NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) { model.paste() }
                }
                .keyboardShortcut("v")
                Button("Select All") { NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil) }
                    .keyboardShortcut("a")
                Divider()

                Button("Copy to Mac…") { model.save(model.selected) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.savingToMac || !model.selected.contains(where: \.transferable))
                Button("Delete…") { model.confirmDelete(model.selected) }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selected.isEmpty)
            }
            CommandMenu("View") {
                ForEach(Array(BrowserStyle.allCases.enumerated()), id: \.element) { index, style in
                    Button("as " + style.title) { model.setStyle(style) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
                Divider()
                Button("Refresh") { model.refresh() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.device?.ready != true)
            }
        }
    }
}

private struct BrowserWindow: View {
    @ObservedObject var model: BrowserModel
    @FocusState private var folderNameFocused: Bool

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 170, ideal: 198, max: 260)
        } detail: {
            detail
                .navigationTitle(title)
                .navigationSubtitle(model.device?.ready == true ? model.device?.name ?? "" : "")
                .searchable(text: $model.query, placement: .toolbar, prompt: "Search This Folder")
        }
        .toolbar { toolbar }
        .task { await model.pollDevices() }
        .alert("Android Files", isPresented: Binding(
            get: { model.operationError != nil },
            set: { if !$0 { model.operationError = nil } }
        )) {
            Button("OK") { model.operationError = nil }
        } message: {
            Text(model.operationError ?? "")
        }
        .confirmationDialog("Delete from Android?", isPresented: Binding(
            get: { !model.pendingDeletion.isEmpty },
            set: { if !$0 { model.pendingDeletion = [] } }
        ), titleVisibility: .visible) {
            let items = model.pendingDeletion
            Button(items.count == 1 ? "Delete Item" : "Delete \(items.count) Items", role: .destructive) {
                model.pendingDeletion = []
                model.delete(items)
            }
            Button("Cancel", role: .cancel) { model.pendingDeletion = [] }
        } message: {
            if let item = model.pendingDeletion.first, model.pendingDeletion.count == 1 {
                Text("“\(item.entry.name)” will be permanently deleted.")
            } else {
                Text("The selected items will be permanently deleted.")
            }
        }
        .sheet(isPresented: $model.showNewFolder) {
            VStack(alignment: .leading, spacing: 15) {
                Label("New Folder", systemImage: "folder.badge.plus")
                    .font(.headline)
                TextField("Folder name", text: $model.newFolderName)
                    .focused($folderNameFocused)
                HStack {
                    Spacer()
                    Button("Cancel") { model.showNewFolder = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Create") {
                        model.showNewFolder = false
                        model.newFolder(model.newFolderName)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22)
            .frame(width: 365)
            .onAppear {
                model.newFolderName = ""
                folderNameFocused = true
            }
        }
    }

    private var title: String {
        guard model.device?.ready == true else { return "Android Files" }
        return folderName(model.path)
    }

    private func folderName(_ path: String) -> String {
        if path == ADB.storage { return "Internal Storage" }
        if path == "/" { return "Device Root" }
        return String(path.split(separator: "/").last ?? "")
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.serial }, set: { model.selectDevice($0) })) {
            Section("Devices") {
                ForEach(model.devices) { device in
                    HStack(spacing: 8) {
                        Image(systemName: device.id.hasPrefix("emulator-") ? "iphone.gen3" : "iphone")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name).lineLimit(1)
                            if !device.ready {
                                Text(device.state == "unauthorized" ? "Authorization needed" : device.state.capitalized)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .tag(device.id)
                }
                if model.devices.isEmpty {
                    Text("No devices").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.device?.ready == true {
                VStack(alignment: .leading, spacing: 3) {
                    Divider().padding(.bottom, 6)
                    locationButton("Internal Storage", symbol: "internaldrive", path: ADB.storage)
                    locationButton("Device Root", symbol: "externaldrive", path: "/")
                }
                .padding([.horizontal, .bottom], 10)
            }
        }
    }

    private func locationButton(_ title: String, symbol: String, path: String) -> some View {
        Button {
            model.navigate(path)
        } label: {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(model.path == path ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.step(-1) } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(!model.canGoBack || model.device?.ready != true)
            Button { model.step(1) } label: { Label("Forward", systemImage: "chevron.right") }
                .disabled(!model.canGoForward || model.device?.ready != true)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("View", selection: Binding(get: { model.style }, set: model.setStyle)) {
                ForEach(BrowserStyle.allCases) { mode in
                    Image(systemName: mode.symbol).accessibilityLabel(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("View as icons, list, or columns")

            Menu {
                Picker("Sort By", selection: $model.sort) {
                    ForEach(SortField.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Divider()
                Toggle("Ascending", isOn: $model.ascending)
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .help("Sort files")

            Menu {
                Button("New Folder…") { model.showNewFolder = true }
                Button("Copy from Mac…") { chooseFiles() }
                Button("Copy to Mac…") { model.save(model.selected) }
                    .disabled(model.savingToMac || !model.selected.contains(where: \.transferable))
                Button("Paste") { model.paste() }
                Divider()
                Button("Refresh") { model.refresh() }
                Button("Delete…", role: .destructive) { model.confirmDelete(model.selected) }
                    .disabled(model.selected.isEmpty)
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
            .help("File actions")
            .disabled(model.device?.ready != true)
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if let error = model.serverError {
                placeholder("ADB unavailable", symbol: "exclamationmark.triangle", message: error)
            } else if let device = model.device, device.ready {
                if model.style == .columns { columnBrowser } else { browser(model.path, style: model.style) }
                Divider()
                statusBar
            } else if let device = model.device {
                placeholder(
                    device.state == "unauthorized" ? "Authorize This Mac" : "Device Is \(device.state.capitalized)",
                    symbol: "lock.iphone",
                    message: device.state == "unauthorized"
                        ? "Unlock the Android device and allow USB debugging when prompted."
                        : "Reconnect the device or wait for Android to finish starting.")
            } else {
                placeholder("Connect an Android Device", symbol: "cable.connector",
                            message: "Plug in a device with USB debugging enabled, or start an Android emulator.")
            }
            if !model.jobs.isEmpty {
                Divider()
                transfersBar
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func browser(_ path: String, style: BrowserStyle) -> some View {
        let entries = model.visibleEntries(in: path, style: style)
        let active = path == model.selectedFolder
        let child = model.columns.first { remoteParent($0) == path && $0 != path }
        let selection = active ? model.selectedIDs : (style == .columns ? Set([child].compactMap { $0 }) : [])
        return VStack(spacing: 0) {
            if style == .list { listHeader }
            ZStack {
                FileCollection(model: model, entries: entries, folder: path, style: style,
                               selection: selection, expanded: style == .list ? model.expandedFolders : [],
                               columnFocus: model.columnFocus)
                if let error = model.folderErrors[path] {
                    placeholder("Cannot Open Folder", symbol: "folder.badge.exclamationmark", message: error)
                        .allowsHitTesting(false)
                } else if model.folders[path] == nil {
                    ProgressView().controlSize(.small).allowsHitTesting(false)
                } else if entries.isEmpty {
                    let isSearching = path == model.path && !model.query.isEmpty
                    placeholder(isSearching ? "No Matches" : "Empty Folder",
                                symbol: isSearching ? "magnifyingglass" : "folder",
                                message: isSearching ? nil : "Drop files here to copy them to Android.")
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: path) { model.load(path) }
    }

    private var columnPreview: RemoteItem? {
        guard model.selected.count == 1, let entry = model.selected.first, !entry.directory, let serial = model.serial else { return nil }
        return RemoteItem(serial: serial, entry: entry)
    }

    private var columnBrowser: some View {
        ScrollViewReader { reader in
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(model.columns, id: \.self) { column in
                            VStack(alignment: .leading, spacing: 0) {
                                Text(folderName(column))
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .frame(maxWidth: .infinity, minHeight: 29, alignment: .leading)
                                    .background(.bar)
                                Divider()
                                browser(column, style: .columns)
                            }
                            .frame(width: 220, height: geometry.size.height)
                            .id(column)
                            Divider()
                        }
                        if let preview = columnPreview {
                            FilePreviewColumn(model: model, entry: preview.entry)
                                .id(preview)
                                .frame(width: 254, height: geometry.size.height)
                            Divider()
                        }
                    }
                }
                .onChange(of: columnPreview, initial: true) {
                    if let preview = columnPreview {
                        reader.scrollTo(preview, anchor: .trailing)
                    } else {
                        reader.scrollTo(model.path, anchor: .trailing)
                    }
                }
                .onChange(of: model.path) {
                    if let preview = columnPreview {
                        reader.scrollTo(preview, anchor: .trailing)
                    } else {
                        reader.scrollTo(model.path, anchor: .trailing)
                    }
                }
                .onChange(of: model.columnFocus) {
                    if let focus = model.columnFocus { reader.scrollTo(focus.folder) }
                }
            }
        }
    }

    private var listHeader: some View {
        HStack(spacing: 0) {
            columnHeader(.name, width: nil, alignment: .leading)
            columnHeader(.date, width: 130, alignment: .leading)
            columnHeader(.size, width: 74, alignment: .trailing)
                .padding(.trailing, 14)
            columnHeader(.kind, width: 89, alignment: .leading)
        }
        .padding(.leading, 38)
        .padding(.trailing, 5)
        .frame(height: 27)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func columnHeader(_ field: SortField, width: CGFloat?, alignment: Alignment) -> some View {
        Button {
            if model.sort == field { model.ascending.toggle() } else { model.sort = field; model.ascending = true }
        } label: {
            HStack(spacing: 4) {
                Text(field.rawValue)
                if model.sort == field {
                    Image(systemName: model.ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: alignment)
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .frame(width: width)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.columns, id: \.self) { folder in
                    Button(folderName(folder)) { model.navigate(folder) }
                }
                if model.path != "/" { Button("Parent Folder") { model.navigate(remoteParent(model.path)) } }
            } label: {
                Label(model.path, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(-1)
            Spacer()
            let count = model.visibleEntries(in: model.path, style: model.style).count
            let countLabel = count == 1 ? "1 item" : "\(count) items"
            Text(model.selectedIDs.isEmpty ? countLabel : "\(model.selectedIDs.count) selected")
                .fixedSize()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 13)
        .frame(height: 28)
        .background(.bar)
    }

    private var transfersBar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.jobs.values.sorted { $0.date < $1.date }) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(job.title).font(.caption.weight(.semibold))
                            if let progress = job.progress {
                                Text(progress.name).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 10)
                            if let progress = job.progress {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(progress.speed), countStyle: .file) + "/s")
                                if let seconds = progress.remaining {
                                    Text(TransferProgress.timeLeft(seconds))
                                }
                            }
                        }
                        .font(.caption)
                        if let progress = job.progress, progress.total > 0 {
                            ProgressView(value: progress.fraction)
                                .accessibilityLabel(job.title)
                                .accessibilityValue(progress.fraction.formatted(.percent.precision(.fractionLength(0))))
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .accessibilityLabel(job.title)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(height: min(CGFloat(model.jobs.count) * 51, 112))
        .background(.bar)
    }

    private func placeholder(_ title: String, symbol: String, message: String?) -> some View {
        VStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to Android"
        let folder = model.activeFolder
        let serial = model.serial
        panel.begin { response in
            if response == .OK { model.upload(panel.urls, into: folder, serial: serial) }
        }
    }
}

@MainActor
private final class FilePreviewState: ObservableObject {
    @Published var image: NSImage?
    var request: UUID?
}

private struct FilePreviewColumn: View {
    let model: BrowserModel
    let entry: Entry
    @StateObject private var preview = FilePreviewState()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Image(nsImage: preview.image ?? NSWorkspace.shared.icon(for: entry.type ?? .data))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(height: preview.image == nil ? 112 : 178)
                    .padding(.vertical, 10)
                    .accessibilityLabel("File preview")
                Text(entry.name)
                    .font(.headline)
                    .textSelection(.enabled)
                    .lineLimit(4)
                Divider()
                LabeledContent("Kind", value: entry.kind)
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                LabeledContent("Modified", value: entry.modified.formatted(date: .abbreviated, time: .shortened))
            }
            .font(.callout)
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            preview.request = model.preview(entry) { image in preview.image = image }
        }
        .onDisappear {
            if let request = preview.request { model.cancelPreview(request) }
            preview.request = nil
        }
    }
}
