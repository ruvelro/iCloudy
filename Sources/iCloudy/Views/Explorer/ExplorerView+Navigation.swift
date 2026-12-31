import SwiftUI
import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

extension ExplorerView {
    var navigation: some View {
        // The toolbar belongs to the window, not a navigation column. An ordinary split view keeps its
        // leading controls anchored to the traffic lights when the sidebar is resized or hidden.
        HSplitView {
            VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Label("iCloudy", systemImage: "cloud.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .center).padding(.top, 20)
                Button { model.preview.close(); model.ui.showGlobalSearch = true } label: {
                    Label("Buscar en todas las nubes", systemImage: "magnifyingglass").frame(maxWidth: .infinity, alignment: .leading).padding(Layout.sidebarInner)
                        .contentShape(Rectangle())
                        .sidebarRow(selected: model.ui.showGlobalSearch)
                }.buttonStyle(.plain)
                Picker("", selection: $sidebarTab) {
                    ForEach(SidebarTab.allCases) { tab in
                        Text(tab == .favourites && !model.favorites.isEmpty ? "\(tab.title) (\(model.favorites.count))" : tab.title).tag(tab)
                    }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.large)
                ScrollView {
                  if sidebarTab == .clouds {
                    VStack(spacing: 5) {
                        // ↑ and ↓ walk the clouds while one of them has the focus.
                        ForEach(model.accounts) { account in
                            // Not a Button: on macOS a button keeps the mouse from the moment it is pressed, so a drag that
                            // starts on it never reaches `onDrag`, and the clouds could not be dragged into a new order.
                            // A tap does the same as the button did and leaves the drag alone, as on the tabs.
                            HStack(spacing: 10) {
                                AccountIcon(account: account, appearance: model.appearance(for: account))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(model.accountTitle(account)).fontWeight(.medium).foregroundStyle(model.appearance(for: account).tint.color).lineLimit(1)
                                    Text(account.email).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    if !model.appearance(for: account).alias.isEmpty { Text(account.cloud.title).font(.caption2).foregroundStyle(.secondary) }
                                    StorageUsageView(account: account, state: model.storageQuotas[account.id]).padding(.top, 3)
                                    if model.isRenewing(account) {
                                        Label("Renovando la sesión…", systemImage: "arrow.clockwise").font(.caption2).foregroundStyle(.secondary)
                                    } else if model.isExpired(account) {
                                        Label("Sesión caducada · Vuelve a conectar", systemImage: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                                Spacer(minLength: 0)
                            }.padding(Layout.sidebarInner).contentShape(Rectangle())
                                .sidebarRow(selected: model.selectedAccountID == account.id && !model.ui.showGlobalSearch,
                                            tint: model.appearance(for: account).tint.color)
                                .onTapGesture { model.select(account.id) }
                                // Reachable with Tab and the arrows, not only with the mouse: the row takes the focus
                                // and Return or Space opens it, as a button would.
                                .focusable()
                                .focused($sidebarFocus, equals: account.id)
                                .onKeyPress(keys: [.return, .space]) { _ in model.select(account.id); return .handled }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(model.selectedAccountID == account.id ? [.isSelected, .isButton] : .isButton)
                                .accessibilityHint("Abre esta nube. Las flechas pasan a la siguiente.")
                                .accessibilityAction { model.select(account.id) }
                                // Dragging a cloud onto another puts it there, the same as with the tabs.
                                .onDrag {
                                    draggingAccount = account.id
                                    return NSItemProvider(object: account.id as NSString)
                                }
                                .onDrop(of: [.text], delegate: AccountReorder(target: account.id, dragging: $draggingAccount, model: model))
                                .contextMenu {
                                    if model.isExpired(account) {
                                        Button("Volver a conectar…") { Task { await model.reconnect(account) } }.disabled(model.ui.connecting)
                                        Divider()
                                    }
                                    Button("Personalizar nube…") { model.ui.appearanceAccount = account }
                                    Button("Actualizar espacio") { model.refreshStorage(account, force: true) }
                                    Button("Ver qué ocupa espacio…") { model.openUsage(account: account) }
                                    if account.capabilities.links.manage {
                                        Button("Enlaces compartidos…") { model.requestLinkInventory(account) }
                                    }
                                    if model.accounts.count > 1 {
                                        Divider()
                                        Button("Mover arriba") { withAnimation(Motion.quick) { model.moveAccount(account, by: -1) } }
                                            .disabled(!model.canMoveAccount(account, by: -1))
                                        Button("Mover abajo") { withAnimation(Motion.quick) { model.moveAccount(account, by: 1) } }
                                            .disabled(!model.canMoveAccount(account, by: 1))
                                    }
                                    Divider()
                                    Button("Desconectar cuenta…", role: .destructive) {
                                        model.ui.pendingDisconnect = account
                                    }.disabled(!model.canDisconnect(account))
                                    if !model.canDisconnect(account) {
                                        Text("Pausa o termina las transferencias de esta cuenta")
                                    }
                                }
                        }
                        CryptomatorSidebarSection(model: model, vaults: model.cryptomator)
                        if model.loadingAccounts {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Abriendo el Llavero…").font(.caption).foregroundStyle(.secondary)
                            }.padding(Layout.sidebarInner)
                        }
                        LinkAuditNotice(model: model, auditor: model.linkAuditor)
                        if !model.mirrors.mirrors.isEmpty { MirrorList(model: model, mirrors: model.mirrors) }
                        if !model.offline.pins.isEmpty || !model.offline.notices.isEmpty { OfflineList(model: model, store: model.offline) }
                    }
                    .onMoveCommand { direction in
                        guard let focused = sidebarFocus, let index = model.accounts.firstIndex(where: { $0.id == focused }) else { return }
                        let step = direction == .up ? -1 : (direction == .down ? 1 : 0)
                        guard step != 0, model.accounts.indices.contains(index + step) else { return }
                        sidebarFocus = model.accounts[index + step].id
                    }
                  } else {
                    FavoritesList(model: model)
                  }
                }
                Spacer(minLength: 0)
                // One small, quiet action, kept apart from the list by a rule so it reads as the edge of the
                // sidebar rather than as one more row of it. Configuración used to sit here too, which said the
                // same thing twice: the toolbar carries it, and the toolbar is where it stays.
                Divider().padding(.top, 4)
                Button { model.ui.showConnect = true } label: {
                    Label("Añadir cuenta", systemImage: "plus.circle").font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary)

            }.padding(.horizontal, Layout.sidebarOuter).padding(.bottom, 16)
                Divider()
                Label(model.isOnline ? L("Solo se descarga lo que eliges") : L("Sin conexión"), systemImage: model.isOnline ? "internaldrive" : "wifi.slash")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.horizontal, Layout.margin)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.footerHeight)
            }
            // Keep both panes alive when collapsed: changing the split's children would recreate the
            // detail view, losing table scroll position or cancelling an in-flight global search.
            .frame(minWidth: sidebarVisible ? 230 : 0, idealWidth: sidebarVisible ? 260 : 0,
                   maxWidth: sidebarVisible ? 320 : 0, maxHeight: .infinity)
            .background(VisualEffect(material: .sidebar).ignoresSafeArea())
            .clipped().opacity(sidebarVisible ? 1 : 0)
            .accessibilityHidden(!sidebarVisible).allowsHitTesting(sidebarVisible)
            Group {
            // No account yet, or none left: the welcome, with every kind of cloud to start from (Views/Welcome).
            if model.showsWelcome {
                WelcomeView(model: model)
            } else if model.ui.showGlobalSearch {
                GlobalSearchView(model: model, search: model.globalSearch, saved: model.savedSearches)
            } else {
            VStack(spacing: 0) {
                if model.onboarding.offersNextSteps {
                    NextStepsBanner(model: model) { sidebarTab = .favourites }
                    Divider()
                }
                // With one pane its header spans the transfers drawer, as it always did; with two, each pane has
                // its own tabs and header and they sit beside the drawer.
                if !model.isSplit {
                    if model.workspace.panes[0].tabs.count > 1 {
                        BrowserTabBar(model: model, pane: 0)
                        Divider()
                    }
                    header(0)
                    Divider()
                }
                // The file area and the transfers drawer sit side by side, so opening the drawer narrows the
                // listing instead of eating the height where the files are.
                HStack(spacing: 0) {
                    if model.isSplit {
                        HSplitView {
                            paneColumn(0)
                            paneColumn(1)
                        }
                    } else {
                        paneBody(0)
                    }
                    if showTransfers {
                        Divider()
                        TransferPanel(model: model, queue: model.queue, history: model.history)
                            .frame(width: Layout.transferDrawer)
                            .transition(.move(edge: .trailing))
                    }
                }
                if !model.editor.sessions.isEmpty {
                    Divider()
                    EditingBar(model: model, editor: model.editor)
                }
                Divider()
                HStack {
                    Text(model.visibleFiles.count == 1 ? L("1 elemento") : L("\(model.visibleFiles.count) elementos"))
                    if selectedCount > 0 {
                        Text("·")
                        Text(selectedCount == 1 ? L("1 seleccionado") : L("\(selectedCount) seleccionados"))
                            .foregroundStyle(.primary)
                    }
                    if model.downloadedCount > 0 {
                        Text("·")
                        Label("\(model.downloadedCount) en este Mac", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Spacer()
                    if model.canWrite { Text("Arrastra aquí para subir una copia") }
                    else if model.inTrash { Text("Papelera · restaura o elimina definitivamente") }
                    else if model.account != nil { Text("Lista de solo lectura · abre una carpeta para subir") }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.horizontal, Layout.margin).frame(height: Layout.footerHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle(model.account.map { model.accountTitle($0) } ?? "iCloudy")
            // Something started moving, so show it. Closing the drawer by hand keeps it closed until the next one.
            .onChange(of: model.transfers.count) { _, count in
                guard count > 0, !showTransfers else { return }
                withAnimation(Motion.drawer) { showTransfers = true }
            }
            }
            }
            .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            // The selection's details, beside the list rather than over it, as the Finder's Get Info panel is.
            .inspector(isPresented: sheets.showInspector) {
                InspectorView(model: model).inspectorColumnWidth(min: 220, ideal: 270, max: 380)
            }
        }
        .background(ExplorerWindowChrome())
        .background(ExplorerWindowReader())
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { sidebarVisible.toggle() }
                } label: { Label("Barra lateral", systemImage: "sidebar.left") }
                .help(sidebarVisible ? "Ocultar barra lateral" : "Mostrar barra lateral")
                .keyboardShortcut("s", modifiers: [.command, .control])
                Text(model.account.map { model.accountTitle($0) } ?? "iCloudy")
                    .font(.headline).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                    .help(model.account.map { model.accountTitle($0) } ?? "iCloudy")
                // A flexible space is the only way to send the action buttons to the trailing edge: without it the
                // toolbar packs every item against the leading side, whatever placement they declare.
                Spacer()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                SettingsLink { Label("Configuración", systemImage: "gearshape") }
                    .help("Abrir Configuración (⌘,)")
                if !model.ui.showGlobalSearch { explorerActions }
            }
        }
    }

    /// One pane's content below its header: the welcome, the banners about its account and its list.
    func paneBody(_ pane: Int) -> some View {
        let tab = model.tab(inPane: pane)
        let paneAccount = model.account(of: tab)
        return VStack(spacing: 0) {
                    if paneAccount == nil {
                        // Greedy, so the block above it stays anchored to the top instead of floating in the middle.
                        ContentUnavailableView {
                            Label("Tus archivos, en un solo lugar", systemImage: "cloud")
                        } description: {
                            Text("Conecta una nube para explorar tus carpetas y transferir archivos cuando lo necesites.")
                        } actions: {
                            Button("Conectar una cuenta") { model.ui.showConnect = true }.buttonStyle(.borderedProminent)
                            Button("Explorar demo sin cuenta") { model.enableDemo() }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        if paneAccount?.isDemo == true {
                            HStack {
                                Label("DEMO LOCAL · Ningún archivo se envía a Internet", systemImage: "testtube.2").font(.caption)
                                Spacer()
                                Toggle("Sin conexión", isOn: $model.demoOffline).toggleStyle(.checkbox)
                                Button("Simular corte") { model.failNextDemoTransfer() }.help("La siguiente operación fallará una vez para probar el reintento")
                            }.padding(.horizontal, Layout.margin).padding(.vertical, 10).background(Color.orange.opacity(0.12))
                        }
                        if !model.isOnline {
                            HStack {
                                Label("Sin conexión. Las transferencias se han pausado y se reanudarán solas al volver la red; los listados pueden no estar al día.", systemImage: "wifi.slash")
                                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                            }.padding(.horizontal, Layout.margin).padding(.vertical, 10).background(Color.orange.opacity(0.12))
                        }
                        if let account = paneAccount, model.isExpired(account) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    if model.isRenewing(account) {
                                        Label("Renovando la sesión sin molestarte. Si no sale, aparecerá el botón para entrar a mano.", systemImage: "arrow.clockwise")
                                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        Label("La sesión de esta cuenta ha caducado o se ha revocado. Los archivos no se pueden consultar hasta volver a conectarla.", systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                                    }
                                    // What the provider said, when it said anything. Without this, a provider that
                                    // drops sessions for its own reasons is impossible to diagnose from a report.
                                    if let reason = model.expiryReason(account) {
                                        Text(reason).font(.caption2).foregroundStyle(.secondary)
                                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer()
                                if model.isRenewing(account) { ProgressView().controlSize(.small) }
                                else { Button("Volver a conectar…") { Task { await model.reconnect(account) } }.disabled(model.ui.connecting) }
                            }.padding(.horizontal, Layout.margin).padding(.vertical, 10).background(Color.orange.opacity(0.12))
                        }
                        CryptomatorBanner(model: model, pane: pane)
                        tabFileBrowser(pane)
                    }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The header of one pane. It reads that pane's tab; its buttons act on the focused pane, which is this one by
    /// the time they are clicked. Only the focused pane's buttons answer to the keyboard.
    func header(_ pane: Int) -> some View {
        let tab = model.tab(inPane: pane)
        let paneAccount = model.account(of: tab)
        let keys = pane == model.workspace.focusedPane
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tab.path.last?.name ?? tab.collection.title).font(.system(size: model.isSplit ? 21 : 27, weight: .semibold)).lineLimit(1)
                    Text(paneAccount?.email ?? L("Un explorador sencillo para tus nubes")).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if tab.showingCachedListing {
                    Label(tab.loading ? L("Última copia conocida · actualizando…") : L("Última copia conocida · sin respuesta del proveedor"), systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if tab.loading { ProgressView().controlSize(.small) }
            }
            CollectionPicker(choices: collectionChoices(paneAccount), selection: tab.collection) { model.show($0) }
            HStack {
                // Back and forward retrace the places this tab has shown, across accounts and collections; the
                // chevron beside them climbs to the enclosing folder, as it always did.
                ControlGroup {
                    Button { model.goBack() } label: { Image(systemName: "arrow.left") }
                        .accessibilityLabel("Atrás").help("Atrás (⌘[)")
                        .keyboardShortcut(keys ? KeyboardShortcut("[", modifiers: .command) : nil).disabled(tab.back.isEmpty)
                    Button { model.goForward() } label: { Image(systemName: "arrow.right") }
                        .accessibilityLabel("Adelante").help("Adelante (⌘])")
                        .keyboardShortcut(keys ? KeyboardShortcut("]", modifiers: .command) : nil).disabled(tab.forward.isEmpty)
                }.fixedSize()
                Button { model.back(to: max(0, model.path.count - 1)) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Volver a la carpeta anterior").help("Volver a la carpeta anterior")
                    .keyboardShortcut(keys ? KeyboardShortcut(.upArrow, modifiers: .command) : nil).disabled(tab.path.isEmpty)
                if model.ui.editingPath == pane {
                    EditablePathBar(model: model, pane: pane) { model.ui.editingPath = nil }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            Crumb(title: tab.collection == .files ? L("Inicio") : tab.collection.title,
                                  symbol: tab.collection.icon, current: tab.path.isEmpty) { model.back(to: 0) }
                            ForEach(Array(tab.path.enumerated()), id: \.element.id) { index, folder in
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                                Crumb(title: folder.name, symbol: nil, current: index == tab.path.count - 1) { model.back(to: index + 1) }
                            }
                        }.padding(.vertical, 1)
                    }
                    // The crumbs as text, to type a path over them. Only "Mis archivos" has paths to type.
                    if tab.collection == .files, paneAccount != nil {
                        Button { model.focusPane(pane); model.ui.editingPath = pane } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless).help("Escribir una ruta (⌘L)").accessibilityLabel("Escribir una ruta")
                    }
                }
                ChromeField("Filtrar esta carpeta", symbol: "line.3.horizontal.decrease", text: model.search(inPane: pane)).frame(width: model.isSplit ? 150 : 210)
            }
        }.padding(.horizontal, Layout.margin).padding(.top, model.isSplit ? 14 : 20).padding(.bottom, 14)
    }

    /// What the collection picker offers. Never empty, so the row it lives in always has the same height.
    func collectionChoices(_ account: Account?) -> [Collection] {
        account.map { AppModel.collections(for: $0) } ?? [.files]
    }
}

/// Moves the dragged cloud as it passes over the others, so the sidebar shows where it will land before it is dropped.
struct AccountReorder: DropDelegate {
    let target: Account.ID
    @Binding var dragging: Account.ID?
    let model: AppModel

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        withAnimation(Motion.quick) { model.moveAccount(dragging, to: target) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func validateDrop(info: DropInfo) -> Bool { dragging != nil }
    func performDrop(info: DropInfo) -> Bool { dragging = nil; return true }
}
