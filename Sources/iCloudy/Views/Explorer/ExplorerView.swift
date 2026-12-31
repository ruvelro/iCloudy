import SwiftUI
import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

struct ExplorerView: View {
    @Bindable var model: AppModel
    /// Bindings to the window's sheets and confirmations.
    var sheets: Bindable<ExplorerPresentation> { Bindable(model.ui) }
    /// The focused tab's selection. It used to be state of this view, which every tab would have had to share; now
    /// each tab keeps its own and moving to another folder clears it in the model.
    var selected: Set<CloudFile.ID> {
        get { model.selectedIDs }
        nonmutating set { model.selectedIDs = newValue }
    }
    /// The pane files from the Finder are being dragged over, if any.
    @State var dropTarget: Int?
    /// The transfers drawer starts closed and opens itself when something is transferring.
    @State var showTransfers = false
    /// The cloud of the sidebar that has the keyboard: ↑ and ↓ move it, Return or Space opens that cloud.
    @FocusState var sidebarFocus: Account.ID?
    /// Letters typed over the list, to select by name.
    @State var typeSelect = TypeSelect()
    @State var previewFollow: Task<Void, Never>?
    @State var sidebarVisible = true
    /// Which half of the sidebar is showing. Favourites used to live under every account, so reaching them on a Mac
    /// with six clouds connected meant scrolling past all of them.
    @State var sidebarTab = SidebarTab.clouds
    /// The account being dragged to a new place in the sidebar, if any.
    @State var draggingAccount: Account.ID?
    /// Which pane's list has the keyboard. Tab moves it to the other pane when there are two.
    @FocusState var focusedList: Int?
    /// Where a run of files starts when one is taken with Shift held down.
    @State var anchor: CloudFile.ID?
    @Environment(\.undoManager) var undoManager
    /// Width of each pane's grid, so the arrow keys know how many items a row holds.
    @State var gridWidths: [Int: CGFloat] = [:]
    /// The item the arrow keys move from: the last one reached with them, or the last one clicked.
    @State var cursor: CloudFile.ID?

    var body: some View {
        navigation
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { model.undoManager = undoManager }
        .cryptomatorSheets(model: model)
        .background(PaneKeyMonitor(enabled: model.isSplit) { model.focusOtherPane(); focusedList = model.workspace.focusedPane })
        .confirmationDialog(paneMoveTitle, isPresented: Binding(get: { model.ui.pendingPaneMove != nil }, set: { if !$0 { model.ui.pendingPaneMove = nil } }), titleVisibility: .visible, presenting: model.ui.pendingPaneMove) { request in
            Button("Copiar y luego quitar el original", role: .destructive) { model.ui.pendingPaneMove = nil; model.startPaneMove(request) }
            Button("Solo copiar") {
                model.ui.pendingPaneMove = nil
                model.enqueueCrossCloud(request.files, from: request.source, to: request.target, parent: request.parent, destinationPath: request.destinationPath)
            }
            Button("Cancelar", role: .cancel) { model.ui.pendingPaneMove = nil }
        } message: { request in Text(paneMoveMessage(request)) }
        .sheet(isPresented: sheets.showConnect) { ConnectView(model: model) }
        .sheet(item: sheets.appearanceAccount) { account in AccountAppearanceEditor(model: model, account: account) }
        .sheet(isPresented: sheets.showNameDialog) {
            VStack(alignment: .leading, spacing: 18) {
                Text(model.ui.editingFile == nil ? L("Nueva carpeta") : L("Renombrar")).font(.title2)
                TextField("Nombre", text: sheets.editName).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Cancelar") { model.ui.showNameDialog = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Guardar") { Task { await model.commitName() } }.keyboardShortcut(.defaultAction).disabled(model.ui.editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24).frame(width: 390)
        }
        .sheet(item: sheets.relocation) { request in FolderPickerView(model: model, request: request) }
        .sheet(isPresented: sheets.showGoToFolder) { GoToFolderView(model: model) }
        .sheet(item: sheets.batchRename) { request in BatchRenameView(model: model, request: request) }
        .sheet(item: sheets.crossCloud) { request in CloudTargetPicker(model: model, request: request) }
        .sheet(item: sheets.sharing) { request in SharingView(model: model, request: request) }
        .sheet(item: sheets.publicLinkManager) { request in PublicLinksView(model: model, request: request) }
        .sheet(item: sheets.linkInventory) { account in LinkInventoryView(model: model, account: account) }
        .sheet(item: sheets.permissionsRequest) { request in PermissionsView(model: model, request: request) }
        .sheet(isPresented: sheets.showLinkReview) { LinkReviewView(model: model, auditor: model.linkAuditor) }
        .sheet(item: sheets.versionHistory) { request in VersionsView(model: model, request: request) }
        .sheet(item: sheets.configTransfer) { kind in ConfigTransferView(model: model, kind: kind) }
        .sheet(item: Binding(get: { model.queue.conflict }, set: { _ in })) { request in
            ConflictView(queue: model.queue, request: request)
        }
        .background(TransferPlanHost(planner: model.planner))
        .onChange(of: selected) {
            guard model.preview.isVisible, Prefs.bool(Prefs.previewFollowsSelection, default: true) else { return }
            // Follow the selection like Quick Look, but wait for the arrow keys to settle: each preview is a download.
            previewFollow?.cancel()
            if selected.count == 1 {
                previewFollow = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    previewSelection()
                }
            } else { model.preview.close() }
        }
        .onDisappear { model.preview.close() }
        .alert(model.ui.alertTitle, isPresented: Binding(get: { model.ui.alertMessage != nil }, set: { if !$0 { model.ui.dismissAlert() } })) {
            Button("Aceptar") { model.ui.dismissAlert() }
        } message: { Text(model.ui.alertMessage ?? "") }
        .confirmationDialog("¿Crear un enlace público?", isPresented: Binding(get: { model.ui.pendingShare != nil }, set: { if !$0 { model.ui.pendingShare = nil } }), titleVisibility: .visible) {
            Button("Crear y copiar enlace") {
                if let pending = model.ui.pendingShare { Task { await model.createPublicLink(pending.file, account: pending.account) } }
                model.ui.pendingShare = nil
            }
            Button("Cancelar", role: .cancel) { model.ui.pendingShare = nil }
        } message: {
            Text("Cualquier persona con el enlace podrá ver «\(model.ui.pendingShare?.file.name ?? "")» sin iniciar sesión. El permiso queda en \(model.ui.pendingShare?.account.cloud.title ?? L("la nube")) hasta que lo revoques desde su web.")
        }
        .modifier(TemporaryLinkDialog(model: model))
        .confirmationDialog(trashTitle, isPresented: Binding(get: { model.ui.pendingTrash != nil }, set: { if !$0 { model.ui.pendingTrash = nil } }), titleVisibility: .visible) {
            Button(model.account?.capabilities.reversibleTrash == false ? "Eliminar definitivamente" : "Enviar a la papelera", role: .destructive) {
                if let files = model.ui.pendingTrash { Task { await model.trash(files) } }
                model.ui.pendingTrash = nil
            }
            Button("Cancelar", role: .cancel) { model.ui.pendingTrash = nil }
        } message: {
            Text(model.account?.capabilities.reversibleTrash == false
                 ? L("Este servidor no tiene papelera: lo que elimines se borra de forma definitiva, con todo el contenido de las carpetas. iCloudy no puede deshacerlo.")
                 : model.account?.cloud == .volume ? L("Los elementos van a la papelera del Mac y se pueden restaurar desde el Finder.")
                 // Telegram has no bin of its own: iCloudy stops listing the items, and the messages stay in the channel.
                 : model.account?.cloud == .telegram ? L("Los elementos dejan de aparecer en iCloudy, pero sus mensajes siguen en el canal: desde la app de Telegram puedes verlos y descargarlos. Las carpetas se envían con todo su contenido. iCloudy no borra ningún mensaje de un canal, nunca.")
                 : model.account?.capabilities.trashListing == true ? L("Los elementos van a la papelera de \(model.account?.cloud.title ?? L("la nube")), con todo el contenido de las carpetas. Desde la pestaña Papelera se pueden restaurar o eliminar definitivamente.")
                 : L("Los elementos van a la papelera de \(model.account?.cloud.title ?? L("la nube")) y se pueden restaurar desde su web. Las carpetas se envían con todo su contenido."))
        }
        .confirmationDialog(purgeTitle, isPresented: Binding(get: { model.ui.pendingPurge != nil }, set: { if !$0 { model.ui.pendingPurge = nil } }), titleVisibility: .visible) {
            Button("Eliminar definitivamente", role: .destructive) {
                if let files = model.ui.pendingPurge { Task { await model.deletePermanently(files) } }
                model.ui.pendingPurge = nil
            }
            Button("Cancelar", role: .cancel) { model.ui.pendingPurge = nil }
        } message: {
            Text("Se borra de \(model.account?.cloud.title ?? L("la nube")) sin pasar por la papelera, con todo el contenido de las carpetas. Ni iCloudy ni el proveedor pueden deshacerlo.")
        }
        .confirmationDialog("¿Vaciar la papelera?", isPresented: sheets.pendingEmptyTrash, titleVisibility: .visible) {
            Button("Vaciar papelera", role: .destructive) {
                model.ui.pendingEmptyTrash = false
                Task { await model.emptyTrash() }
            }
            Button("Cancelar", role: .cancel) { model.ui.pendingEmptyTrash = false }
        } message: {
            Text("Todo lo que hay en la papelera de \(model.account?.cloud.title ?? L("la nube")) se elimina de forma definitiva, también lo que otras aplicaciones hayan enviado ahí. No se puede deshacer.")
        }
        .confirmationDialog("¿Desconectar esta cuenta?", isPresented: Binding(get: { model.ui.pendingDisconnect != nil }, set: { if !$0 { model.ui.pendingDisconnect = nil } }), titleVisibility: .visible, presenting: model.ui.pendingDisconnect) { account in
            Button("Desconectar", role: .destructive) { model.disconnect(account) }
            Button("Cancelar", role: .cancel) {}
        } message: { account in
            Text("\(account.cloud.title) · \(account.email)\nSe eliminará la sesión local, sin borrar archivos de la nube ni descargas. Los favoritos y las transferencias pausadas se conservan para cuando vuelvas a conectar esta cuenta. No se revoca el permiso en el proveedor.")
                + Text(model.offlineDisconnectNote(account))
        }
    }

    /// The files between two of them, in the order the list shows. Shift picking a run had no equivalent in the
    /// grid at all, so taking twenty files meant twenty Command-clicks.
    /// Items per row of the icon grid at this width: adaptive cells of at least 140 points, 16 apart, inside the margins.
    static func gridColumns(width: CGFloat) -> Int {
        max(1, Int((width - 2 * Layout.margin + 16) / (140 + 16)))
    }

    /// Where an arrow key goes in a grid of `count` items laid out `columns` to a row. Nothing selected starts at the
    /// first item; the edges stop the movement rather than wrapping round.
    static func gridStep(from index: Int?, dx: Int, dy: Int, columns: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let index else { return 0 }
        let target = index + dx + dy * max(columns, 1)
        if dx != 0, target / max(columns, 1) != index / max(columns, 1) { return index }
        return (0..<count).contains(target) ? target : index
    }

    static func range(from: CloudFile.ID, to: CloudFile.ID, in files: [CloudFile]) -> Set<CloudFile.ID> {
        guard let first = files.firstIndex(where: { $0.id == from }), let last = files.firstIndex(where: { $0.id == to }) else { return [to] }
        return Set(files[min(first, last)...max(first, last)].map(\.id))
    }

}
