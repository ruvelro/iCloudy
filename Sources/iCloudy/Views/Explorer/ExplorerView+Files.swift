import SwiftUI
import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

extension ExplorerView {
    /// The list of one pane. What it draws comes from that pane's tab; what it does goes to the focused pane, which
    /// a click in this one has already made it.
    func fileList(_ pane: Int) -> some View {
        let tab = model.tab(inPane: pane)
        // A click on a header sorts by that column, and a second one turns the direction round; the tab keeps both.
        // Which columns show, how wide and in what order is the table's own customization, kept in the settings: the
        // header's context menu hides and shows them, and so does the View menu.
        let groups = model.groupedFiles(inPane: pane)
        return Table(of: CloudFile.self, selection: model.selection(inPane: pane), sortOrder: model.sortOrder(inPane: pane),
                     columnCustomization: Bindable(model.explorer).columns) {
            TableColumn("Nombre", value: \.name) { file in
                let facts = RowFacts(model, file, in: tab)
                HStack(spacing: 8) {
                    // Folders carry no cloud/Mac badge: iCloudy cannot claim that everything inside is present and
                    // current. A folder kept offline is the exception, because then the refresh does know.
                    Group {
                        FileStateBadge(file: file, local: facts.local, offline: facts.offline)
                    }.frame(width: 15)
                    FileIcon(file: file)
                    Text(file.name).lineLimit(1)
                    if facts.favorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                }.padding(.vertical, 5)
                    // VoiceOver reads the row as its name, with what the badges say as its value.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(file.name)
                    .accessibilityValue(rowStatus(file, facts))
                    .overlay { if file.isFolder { MiddleClick { model.openInNewTab(file) } } }
                    .paneDragSource { model.paneDragProvider(for: file, pane: pane) }
            }.width(min: 200, ideal: 320)
                .customizationID(FileColumn.name.rawValue).disabledCustomizationBehavior(.visibility)
            TableColumn("Modificado", value: \.sortDate) { file in
                Text(file.modified?.formatted(date: .abbreviated, time: .omitted) ?? "—").foregroundStyle(.secondary)
            }.width(min: 90, ideal: 125).customizationID(FileColumn.modified.rawValue)
            TableColumn("Tamaño", value: \.sortSize) { file in
                Text(file.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—").foregroundStyle(.secondary)
            }.width(min: 60, ideal: 85).customizationID(FileColumn.size.rawValue)
            TableColumn("Tipo", value: \.kindSortKey) { file in
                Text(file.kindDescription).foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 80, ideal: 140).customizationID(FileColumn.kind.rawValue).defaultVisibility(.hidden)
            TableColumn("Suma de comprobación") { file in
                Text(file.checksumSummary ?? "—").foregroundStyle(.secondary).lineLimit(1).monospaced()
                    .help(file.checksum.map { $0.algorithm.title + ": " + $0.value } ?? L("El proveedor no lista una suma para este elemento."))
            }.width(min: 90, ideal: 170).customizationID(FileColumn.checksum.rawValue).defaultVisibility(.hidden)
            TableColumn("Estado") { file in
                Text(model.statusDescription(file, in: tab)).foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 90, ideal: 160).customizationID(FileColumn.status.rawValue).defaultVisibility(.hidden)
        } rows: {
            // Grouped, each heading is a section of the table; ungrouped there is a single, untitled one, drawn as
            // the plain list it always was.
            if model.explorer.grouping == .none {
                ForEach(tab.visibleFiles) { TableRow($0) }
            } else {
                ForEach(groups) { group in
                    Section(group.title) { ForEach(group.items) { TableRow($0) } }
                }
            }
        }
        // A Table insets its own cells; this brings their text onto the margin shared by the title and the footer.
        .padding(.horizontal, Layout.tableCorrection)
        .focused($focusedList, equals: pane)
        .onDeleteCommand { model.requestDelete(model.selection(selected)) }
        .contextMenu(forSelectionType: CloudFile.ID.self) { ids in
            if ids.count > 1, model.inTrash {
                Button("Restaurar \(ids.count) elementos") { Task { await model.restore(model.selection(ids)) } }
                Divider()
                Button("Eliminar \(ids.count) elementos definitivamente…", role: .destructive) { model.requestPermanentDelete(model.selection(ids)) }
                    .disabled(model.limitation(.permanentDelete, for: model.selection(ids)) != nil)
                    .help(model.limitation(.permanentDelete, for: model.selection(ids)) ?? "")
            } else if ids.count > 1 {
                Button("Descargar \(ids.count) elementos…") { Task { await model.saveMany(model.selection(ids)) } }
                Button("Descargar \(ids.count) elementos como ZIP…") { Task { await model.saveCompressed(model.selection(ids)) } }
                Button("Renombrar \(ids.count) elementos…") { model.requestBatchRename(model.selection(ids)) }.disabled(!model.canWrite)
                Button("Mover \(ids.count) elementos a…") { model.requestRelocation(model.selection(ids), copy: false) }
                Button("Copiar \(ids.count) elementos a…") { model.requestRelocation(model.selection(ids), copy: true) }
                    .disabled(!model.canCopy(model.selection(ids)))
                    .help(model.limitation(.copy, for: model.selection(ids)) ?? "")
                if model.accounts.count > 1 { Button("Enviar \(ids.count) elementos a otra nube…") { model.requestCrossCloud(model.selection(ids)) } }
                otherPaneActions(model.selection(ids))
                Divider()
                Button("Enviar \(ids.count) elementos a la papelera…", role: .destructive) { model.requestTrash(model.selection(ids)) }
                if model.account?.capabilities.permanentDelete == true {
                    Button("Eliminar \(ids.count) elementos definitivamente…", role: .destructive) { model.requestPermanentDelete(model.selection(ids)) }
                        .disabled(model.limitation(.permanentDelete, for: model.selection(ids)) != nil)
                        .help(model.limitation(.permanentDelete, for: model.selection(ids)) ?? "")
                }
            } else if let file = model.selection(ids).first { fileActions(file) }
        } primaryAction: { ids in
            guard let file = model.selection(ids).first else { return }
            openFile(file)
        }
    }

    func fileBrowser(_ pane: Int) -> some View {
        let tab = model.tab(inPane: pane)
        // Looked up once per listing rather than once per cell.
        let account = model.account(of: tab)
        return Group {
            if tab.viewMode == "grid" {
                ScrollViewReader { scroller in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16)], spacing: 18) {
                        ForEach(tab.visibleFiles) { file in
                            let facts = RowFacts(model, file, in: tab)
                            VStack(spacing: 10) {
                                ThumbnailIcon(file: file, account: account, store: model.thumbnails, size: 42)
                                    .overlay(alignment: .bottomTrailing) {
                                        if !file.isFolder || facts.offline != nil {
                                            FileStateBadge(file: file, local: facts.local, offline: facts.offline, size: 14)
                                                .background(Circle().fill(.background).padding(-1))
                                                .offset(x: 8, y: 2)
                                        }
                                    }
                                Text(file.name).font(.callout).lineLimit(2).multilineTextAlignment(.center)
                                if facts.favorite { Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption) }
                            }.frame(maxWidth: .infinity).frame(height: 130).padding(8)
                                .background(tab.selection.contains(file.id) ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { openFile(file) }
                                .onTapGesture {
                                    focusedList = pane
                                    let modifiers = NSEvent.modifierFlags
                                    if modifiers.contains(.command) {
                                        if selected.contains(file.id) { selected.remove(file.id) } else { selected.insert(file.id) }
                                        anchor = file.id
                                    } else if modifiers.contains(.shift), let from = anchor {
                                        selected = Self.range(from: from, to: file.id, in: tab.visibleFiles)
                                    } else {
                                        selected = [file.id]; anchor = file.id
                                    }
                                    cursor = file.id
                                }
                                .contextMenu { fileActions(file) }
                                .overlay { if file.isFolder { MiddleClick { model.openInNewTab(file) } } }
                                .paneDragSource { model.paneDragProvider(for: file, pane: pane) }
                                .accessibilityLabel(file.name)
                                .accessibilityValue(rowStatus(file, facts))
                                .accessibilityHint(file.isFolder ? L("Doble clic o Intro para abrir la carpeta") : L("Espacio para la vista previa"))
                                .accessibilityAddTraits(tab.selection.contains(file.id) ? [.isSelected, .isButton] : .isButton)
                                .id(file.id)
                        }
                    }.padding(.horizontal, Layout.margin).padding(.vertical, 18)
                }.focusable().focusEffectDisabled().focused($focusedList, equals: pane)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidths[pane] = $0 }
                    // The grid had no keyboard at all: no Delete, and no way to take a run of files without
                    // clicking each one with Command held down. The arrows move as they do in the Finder's icon
                    // view, Shift extends the selection and Return opens.
                    .onDeleteCommand { model.requestDelete(model.selection(selected)) }
                    .onMoveCommand { direction in
                        let files = tab.visibleFiles
                        let (dx, dy): (Int, Int) = switch direction {
                        case .left: (-1, 0)
                        case .right: (1, 0)
                        case .up: (0, -1)
                        case .down: (0, 1)
                        @unknown default: (0, 0)
                        }
                        let from = (cursor ?? anchor).flatMap { id in files.firstIndex { $0.id == id } }
                        guard let index = Self.gridStep(from: from, dx: dx, dy: dy, columns: Self.gridColumns(width: gridWidths[pane] ?? 0), count: files.count) else { return }
                        let target = files[index].id
                        if NSEvent.modifierFlags.contains(.shift), let start = anchor { selected = Self.range(from: start, to: target, in: files) }
                        else { selected = [target]; anchor = target }
                        cursor = target
                        withAnimation(Motion.scroll) { scroller.scrollTo(target) }
                    }
                    .onKeyPress(.return) {
                        guard selected.count == 1, let file = model.selection(selected).first else { return .ignored }
                        if file.isFolder { model.navigate(file) } else { previewSelection() }
                        return .handled
                    }
                }
            } else if tab.viewMode == "columns" {
                ColumnBrowserView(model: model, pane: pane) { openFile($0) }
                    .focusable().focusEffectDisabled().focused($focusedList, equals: pane)
                    .onDeleteCommand { model.requestDelete(model.selection(selected)) }
                    .contextMenu {
                        if selected.count == 1, let file = model.selection(selected).first { fileActions(file) }
                    }
            } else { fileList(pane) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onKeyPress(.space) {
            guard selected.count == 1 else { return .ignored }
            previewSelection(); return .handled
        }
        .overlay {
            if tab.visibleFiles.isEmpty && !tab.loading {
                ContentUnavailableView(emptyTitle(tab), systemImage: tab.path.isEmpty ? tab.collection.icon : "folder", description: Text(emptyDescription(tab)))
                    .allowsHitTesting(false)
            }
            // Only where an upload can actually land. The welcome frame used to appear over Recientes and Compartido
            // conmigo as well, and dropping there answered with a telling-off.
            if dropTarget == pane, model.account(of: tab) != nil, tab.isWritableLocation {
                RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.1)).overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                }.overlay { Label("Subir a esta carpeta", systemImage: "arrow.up.doc.fill").font(.title2).padding().background(.regularMaterial, in: Capsule()) }.padding(10).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let local = urls.filter(\.isFileURL)
            // A drop lands in the pane it was dropped on, focused or not.
            model.focusPane(pane)
            guard !local.isEmpty, model.canWrite else { return false }
            model.planUploads(local); return true
        } isTargeted: { targeted in
            if targeted { dropTarget = pane } else if dropTarget == pane { dropTarget = nil }
        }
    }

    /// What a double-click or Return does in any of the three views. ⌘ opens a folder in a tab of its own, as in the
    /// Finder; a single ⌘-click still adds to the selection.
    func openFile(_ file: CloudFile) {
        if file.isFolder, NSEvent.modifierFlags.contains(.command) { model.openInNewTab(file) }
        else if file.isFolder { model.navigate(file) }
        else if file.isGoogleDocument { model.openBrowser(file) }
        else { Task { await model.save(file) } }
    }

    /// What a row's badges and star say, in words: «Carpeta, Disponible sin conexión, favorito».
    func rowStatus(_ file: CloudFile, _ facts: RowFacts) -> String {
        var parts = [file.isFolder ? L("Carpeta") : file.kindDescription]
        if !facts.status.isEmpty { parts.append(facts.status) }
        if facts.favorite { parts.append(L("favorito")) }
        return parts.joined(separator: ", ")
    }
}

/// What a cell shows about a file besides its name, asked of the indexes once per cell. The badge, the star and the
/// VoiceOver value each used to ask again, some of them twice.
@MainActor
struct RowFacts {
    let local: LocalCopyStatus
    let offline: OfflineStatus?
    let favorite: Bool
    let status: String
    init(_ model: AppModel, _ file: CloudFile, in tab: BrowserState) {
        local = model.localStatus(file, in: tab)
        offline = model.offlineStatus(file, in: tab)
        favorite = model.isFavorite(file, in: tab)
        status = model.statusDescription(file, in: tab, local: local, offline: offline)
    }
}
