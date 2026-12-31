// iCloudy — todas tus nubes en una sola ventana del Mac.
// Copyright (C) 2026 ruvelro
//
// This program is free software: you can redistribute it and/or modify it under the terms of the GNU General
// Public License as published by the Free Software Foundation, either version 3 of the License, or (at your
// option) any later version. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
// without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General
// Public License for more details. You should have received a copy of it along with this program; if not, see
// <https://www.gnu.org/licenses/>.

import SwiftUI
import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

/// What the `iCloudyMain` binary calls. The app itself is a library, so the Finder extension can link the same
/// providers; a library cannot carry `@main`, so the entry point is spelled out here instead.
public enum AppLauncher {
    /// `main.swift` runs on the main thread, which is where SwiftUI expects to be entered.
    @MainActor public static func run() { iCloudyApp.main() }
}

struct iCloudyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = AppModel()
    @AppStorage("menuBarEnabled") private var menuBarEnabled = true
    var body: some Scene {
        // A WindowGroup always restores a window at launch and when the Dock icon is clicked; a `Window` scene that
        // the user (or a crash) closed stays closed, leaving the app running with nothing on screen. "Nueva ventana"
        // is removed below, so this still behaves as a single-window app over one shared model.
        WindowGroup(id: "explorer") {
            // While locked the window holds the lock instead of the explorer (App/AppLock.swift).
            LockGate(model: model, compact: false) { ExplorerView(model: model) }
                .background(ExplorerWindowReader())
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { delegate.model = model }
                .onChange(of: menuBarEnabled) { DockIcon.apply() }
                // Opening a Spotlight result brings the app forward on the indexed item.
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return }
                    model.openSpotlightItem(identifier: id)
                }
                .modifier(UpdateCheckTrigger(checker: .shared))
        }
        .defaultSize(width: 1120, height: 740)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            // There is still one window; ⌘T opens a tab in it instead of a second one.
            CommandGroup(replacing: .newItem) {
              // Nothing in the menus acts on the files, or names them, while iCloudy is locked.
              Group {
                Button("Nueva pestaña") { model.newTab() }.keyboardShortcut("t", modifiers: .command)
                // The Finder's keys: ⇧⌘N for a folder, ⌘D to duplicate, ⌘E to eject.
                Button("Nueva carpeta") { model.promptName() }.keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!model.canWrite)
                Button("Duplicar") { Task { await model.duplicate(model.selection(model.selectedIDs)) } }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(model.duplicateLimitation(model.selection(model.selectedIDs)) != nil)
                Button(model.ejectable.map { CryptomatorVaults.isVaultAccount($0.id) ? L("Bloquear la bóveda") : L("Expulsar «\(model.accountTitle($0))»…") } ?? L("Expulsar"))
                { model.eject() }
                    .keyboardShortcut("e", modifiers: .command).disabled(model.ejectable == nil)
                Divider()
                // F5 and F6, as in the two-pane file managers they come from.
                Button("Copiar al otro panel") { model.sendSelectionToOtherPane(move: false) }
                    .keyboardShortcut(KeyEquivalent.function(5), modifiers: []).disabled(!model.isSplit)
                Button("Mover al otro panel") { model.sendSelectionToOtherPane(move: true) }
                    .keyboardShortcut(KeyEquivalent.function(6), modifiers: []).disabled(!model.isSplit)
              }.disabled(model.appLock.isLocked)
            }
            CommandGroup(replacing: .importExport) {
                // Locked, none of them: the sheets would show account names and a configuration could be exported.
                Button("Importar remotos de rclone…") { model.ui.configTransfer = .rclone }.disabled(model.appLock.isLocked)
                Button("Importar una configuración…") { model.ui.configTransfer = .importArchive }.disabled(model.appLock.isLocked)
                Button("Exportar la configuración…") { model.ui.configTransfer = .export }.disabled(model.appLock.isLocked)
            }
            CommandGroup(replacing: .saveItem) {
                // ⌘W closes a tab while there are others and the window with the last one. Any other window with
                // the focus (Configuración, the preview) closes as it always did.
                Button("Cerrar pestaña") {
                    guard let window = NSApp.keyWindow else { return }
                    if window === ExplorerWindowReader.window { model.closeTabOrWindow(window) } else { window.performClose(nil) }
                }.keyboardShortcut("w", modifiers: .command)
                Button("Cerrar ventana") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w", modifiers: [.command, .shift])
            }
            CommandGroup(after: .windowArrangement) {
              Group {
                Divider()
                Button("Mostrar la pestaña anterior") { model.cycleTabs(forward: false) }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift]).disabled(model.tabCount < 2)
                Button("Mostrar la pestaña siguiente") { model.cycleTabs(forward: true) }
                    .keyboardShortcut(.tab, modifiers: .control).disabled(model.tabCount < 2)
                Menu("Ir a la pestaña") {
                    ForEach(1...8, id: \.self) { number in
                        Button("Pestaña \(number)") { model.showTab(number: number) }
                            .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                    }
                    Button("Última pestaña") { model.showTab(number: 9) }.keyboardShortcut("9", modifiers: .command)
                }
              }.disabled(model.appLock.isLocked)
            }
            // The Finder's Go menu: places by path, and (below) the recent ones and the favourites.
            CommandMenu("Ir") {
              Group {
                Button("Ir a la carpeta…") { model.preview.close(); model.ui.showGoToFolder = true }
                    .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(model.accounts.isEmpty)
                Button("Escribir la ruta") { model.ui.editingPath = model.workspace.focusedPane }
                    .keyboardShortcut("l", modifiers: .command)
                    .disabled(model.account == nil || model.collection != .files || model.ui.showGlobalSearch)
                Divider()
                Menu("Carpetas recientes") {
                    ForEach(model.appLock.isLocked ? [] : model.recents.items) { recent in
                        Button(model.recentTitle(recent)) { model.openRecent(recent) }
                    }
                    if !model.recents.items.isEmpty { Divider() }
                    Button("Borrar el menú") { model.recents.clear() }.disabled(model.recents.items.isEmpty)
                }
                Divider()
                // ⌃1 to ⌃9 open the first nine favourites, in the order the sidebar shows them.
                Section("Favoritos") {
                    ForEach(Array((model.appLock.isLocked ? [] : model.favorites).prefix(9).enumerated()), id: \.element.id) { index, favorite in
                        Button(favorite.file.name) { model.openFavorite(favorite) }
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .control)
                    }
                }
              }.disabled(model.appLock.isLocked)
            }
            CommandGroup(after: .appInfo) {
                if model.appLock.enabled {
                    Button(model.appLock.isLocked ? "Desbloquear iCloudy…" : "Bloquear iCloudy") {
                        if model.appLock.isLocked { Task { await model.appLock.unlock() } } else { model.appLock.lock() }
                    }.keyboardShortcut("l", modifiers: [.command, .control])
                    Divider()
                }
              Group {
                // ⇧⌘N is the Finder's New Folder now; adding an account moves to ⌥⌘N.
                Button("Añadir cuenta…") { model.ui.showConnect = true }.keyboardShortcut("n", modifiers: [.command, .option])
                Button("Subir archivos…") { Task { await model.pickUpload() } }.disabled(!model.canWrite)
                Button("Subir comprimido en ZIP…") { Task { await model.pickCompressedUpload() } }.disabled(!model.canWrite)
                Button("Subir el portapapeles") { model.uploadFromPasteboard() }.disabled(!model.canWrite)
                Button("Buscar en todas las nubes") { model.preview.close(); model.ui.showGlobalSearch = true }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Comparar carpetas…") { model.openComparator() }.disabled(model.accounts.isEmpty)
                Button("Buscar duplicados…") { model.openDuplicateFinder() }.disabled(model.accounts.isEmpty)
                Button("Analizar espacio…") { model.openUsage() }.disabled(model.accounts.isEmpty)
              }.disabled(model.appLock.isLocked)
            }
            CommandGroup(after: .toolbar) {
              Group {
                Button(model.isSplit ? "Cerrar el segundo panel" : "Dividir en dos paneles") { model.toggleSplit() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                // Quick Look's own shortcut, besides the space bar in the list.
                Button("Vista rápida") { model.quickLookSelection() }.keyboardShortcut("y", modifiers: .command)
                Button(model.ui.showInspector ? "Ocultar el inspector" : "Mostrar el inspector") { model.ui.showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: .command)
                // The same choice as the context menu of the list's header.
                Menu("Columnas") {
                    ForEach(FileColumn.allCases.filter(\.canHide)) { column in
                        Toggle(column.title, isOn: model.explorer.visibility(of: column))
                    }
                }
                Toggle("Mostrar iCloudy en la barra de menús", isOn: $menuBarEnabled)
              }.disabled(model.appLock.isLocked)
            }
            UpdateCommands(checker: .shared)
        }
        MenuBarExtra("iCloudy", systemImage: "cloud.fill", isInserted: $menuBarEnabled) {
            MenuBarContent(model: model, queue: model.queue)
        }
        Settings { LockGate(model: model) { SettingsView(model: model) }.frame(minWidth: 540, minHeight: 430) }
        // Saved transfer jobs, opened from the transfer panel and the menu bar.
        Window("Trabajos guardados", id: "jobs") { LockGate(model: model) { JobsView(model: model) } }
            .defaultSize(width: 680, height: 460)
        // «Buscar actualizaciones…» and the daily check (Integration/UpdateChecker.swift, docs/DISTRIBUCION.md).
        Window("Actualizaciones", id: UpdateView.windowID) { UpdateView(checker: .shared) }
            .windowResizability(.contentSize)
    }
}
