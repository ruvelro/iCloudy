import SwiftUI
import AppKit

struct SettingsView: View {
    @Bindable var model: AppModel
    var body: some View {
        TabView {
            GeneralSettings(model: model).tabItem { Label("General", systemImage: "gearshape") }
            AppLockSettings(lock: model.appLock).tabItem { Label("Bloqueo", systemImage: "lock") }
            TransferSettings(model: model).tabItem { Label("Transferencias", systemImage: "arrow.up.arrow.down") }
            StorageSettings(model: model).tabItem { Label("Almacenamiento", systemImage: "internaldrive") }
            OfflineSettingsView(model: model, store: model.offline).tabItem { Label("Sin conexión", systemImage: "arrow.down.circle") }
            SpotlightSettings(model: model).tabItem { Label("Spotlight", systemImage: "magnifyingglass") }
            DiagnosticsSettings(model: model).tabItem { Label("Diagnóstico", systemImage: "stethoscope") }
            CryptomatorSettings(model: model, vaults: model.cryptomator).tabItem { Label("Seguridad", systemImage: "lock.shield") }
            ConfigTransferSettings(model: model).tabItem { Label("Importar y exportar", systemImage: "arrow.left.arrow.right.square") }
            UpdateSettings(checker: .shared).tabItem { Label("Actualizaciones", systemImage: "arrow.down.app") }
        }.frame(width: 540, height: 430)
    }
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @AppStorage(Prefs.menuBar) private var menuBar = true
    @AppStorage(Prefs.previewFollowsSelection) private var previewFollows = true
    @AppStorage(Prefs.previewConsentMB) private var previewConsent = 100
    @AppStorage(Prefs.listingCache) private var listingCache = true
    @AppStorage(Prefs.storageStyle) private var storageStyle = StorageStyle.pie.rawValue
    @AppStorage(Prefs.finderIntegration) private var finderIntegration = false
    @AppStorage(Prefs.thumbnails) private var thumbnails = true
    @AppStorage(Prefs.dockIcon) private var dockIcon = true
    @AppStorage(ExternalEditor.autoUploadKey) private var autoUploadEdits = false
    @State private var openAtLogin = LoginItem.isEnabled
    @State private var loginProblem: String?

    var body: some View {
        Form {
            Section {
                Toggle("Abrir iCloudy al iniciar sesión", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { _, on in
                        loginProblem = nil
                        do { try LoginItem.set(on) } catch { loginProblem = error.localizedDescription }
                        openAtLogin = LoginItem.isEnabled || LoginItem.needsApproval
                    }
                if LoginItem.needsApproval {
                    HStack {
                        Text("macOS espera tu aprobación en Ajustes del Sistema.").font(.caption).foregroundStyle(.orange)
                        Button("Abrir Ítems de inicio") { LoginItem.openSettings() }.controlSize(.small)
                    }
                }
                if let loginProblem { Text(loginProblem).font(.caption).foregroundStyle(.red) }
                Toggle("Mostrar el icono en el Dock", isOn: $dockIcon)
                    .disabled(!menuBar)
                    .onChange(of: dockIcon) { DockIcon.apply() }
                Text(menuBar ? "Sin icono en el Dock, iCloudy sigue en la barra de menús: desde ahí se abre la ventana y se ven las transferencias." : "Para quitar el icono del Dock, activa antes el icono de la barra de menús.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Mostrar iCloudy en la barra de menús", isOn: $menuBar)
                    .onChange(of: menuBar) { DockIcon.apply() }
                Toggle("Seguir la selección con la vista previa abierta", isOn: $previewFollows)
                Text("Con esto activado, recorrer la lista con la vista previa abierta descarga cada archivo por el que pasas, tras una pausa corta.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Subir solos los cambios de lo abierto con otra aplicación", isOn: $autoUploadEdits)
                Text("«Abrir con» edita una copia privada. Con esto activado, cada vez que la guardes se sube a su carpeta; si no, iCloudy pregunta. Si el archivo cambió en la nube mientras tanto, se conservan las dos versiones.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Mostrar las nubes en el Finder (experimental)", isOn: $finderIntegration)
                    .disabled(!model.finderIntegrationAvailable)
                    .onChange(of: finderIntegration) { model.syncFinderDomains() }
                Text(model.finderIntegrationAvailable
                     ? "Cada cuenta aparece como una ubicación en la barra lateral del Finder, con sus archivos bajo demanda. Requiere la extensión de archivos, que solo lleva la versión firmada con un identificador de equipo."
                     : "Esta versión no lleva la extensión del Finder: necesita una firma con identificador de equipo de Apple. Los archivos siguen disponibles desde la ventana de iCloudy.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                LabeledContent("Preguntar antes de descargar más de") {
                    HStack {
                        // Typed, not stepped: a zero made every preview ask, and a negative number turned the
                        // limit into the file's own size, which is no limit at all.
                        TextField("Megabytes", value: Binding(get: { previewConsent },
                                                              set: { previewConsent = min(max($0, 10), 2000) }), format: .number)
                            .frame(width: 70).multilineTextAlignment(.trailing).labelsHidden()
                        Text("MB")
                        Stepper("Megabytes antes de preguntar", value: $previewConsent, in: 10...2000, step: 10).labelsHidden()
                    }
                }
                Text("Se aplica a la vista previa. Un archivo de tamaño desconocido siempre pide confirmación.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Picker("Espacio de cada cuenta", selection: $storageStyle) {
                    ForEach(StorageStyle.allCases) { Text($0.title).tag($0.rawValue) }
                }.pickerStyle(.segmented)
                Text("Cómo se dibuja el espacio en la barra lateral. Las dos formas muestran lo mismo —archivos, papelera y otros servicios— y las barras tienen todas el mismo ancho, así que se pueden comparar de un vistazo.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Mostrar miniaturas en la vista de iconos", isOn: $thumbnails)
                    .onChange(of: thumbnails) { model.thumbnails.clearMemory() }
                Text("Fotos, vídeos y PDF de Google Drive, OneDrive, Dropbox, Box, pCloud y los volúmenes. Cada miniatura es una petición pequeña al proveedor y se guarda en este Mac.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Recordar el último listado de cada carpeta", isOn: $listingCache)
                    .onChange(of: listingCache) { _, value in model.listings.enabled = value }
                Text("Muestra al instante lo que había la última vez mientras el proveedor responde, y deja navegar sin conexión. Solo nombres y metadatos.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.formStyle(.grouped)
    }
}

private struct TransferSettings: View {
    @Bindable var model: AppModel
    @AppStorage(Prefs.historyLimit) private var historyLimit = 200
    @AppStorage(Prefs.transferPlan) private var transferPlan = true
    @AppStorage(Prefs.notifyTransfers) private var notify = true

    var body: some View {
        Form {
            Section {
                LabeledContent("Transferencias guardadas en el historial") {
                    HStack {
                        TextField("", value: $historyLimit, format: .number).frame(width: 70).multilineTextAlignment(.trailing)
                        Stepper("", value: $historyLimit, in: 20...2000, step: 20).labelsHidden()
                    }
                }
                .onChange(of: historyLimit) { model.history.limit = max(20, historyLimit) }
                LabeledContent("En el historial ahora") { Text("\(model.history.entries.count)") }
            }
            Section {
                LabeledContent("Cola") {
                    HStack {
                        Button("Pausar todas") { model.queue.pauseAll() }.disabled(!model.queue.hasActive)
                        Button("Reanudar todas") { _ = model.queue.resumeAll() }
                    }
                }
                LabeledContent("Carpetas reflejadas") {
                    HStack {
                        Text("\(model.mirrors.mirrors.count)")
                        Button("Sincronizar ahora") { _ = model.syncAllMirrors() }.disabled(model.mirrors.mirrors.isEmpty)
                    }
                }
                Text("Las transferencias se reanudan solas al recuperar la red y al abrir la app quedan en pausa, nunca se pierden.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Avisar cuando terminen las transferencias", isOn: $notify)
                    .onChange(of: notify) { _, on in if on { TransferNotifier.requestPermission() } }
                Text("Una notificación al acabar cada tanda, con cuántas han ido bien y cuántas no, solo si iCloudy no está en primer plano. Los reflejos de carpetas no avisan.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Mostrar un plan antes de las transferencias grandes", isOn: $transferPlan)
                Text("Con más de \(TransferPlan.fileThreshold) archivos o \(TransferPlanView.bytes(TransferPlan.byteThreshold)), o cuando falta espacio, se muestra antes de empezar cuánto hay que mover, el espacio necesario, lo que ya existe en el destino y lo que no se puede transferir tal cual.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TransferQueueSettings(model: model)
        }.formStyle(.grouped)
    }
}

private struct StorageSettings: View {
    @Bindable var model: AppModel
    @State private var sizes: [Maintenance.Kind: Int64] = [:]
    @State private var measuring = true
    @State private var confirming: Maintenance.Kind?
    @State private var failure: String?

    private var total: Int64 { sizes.values.reduce(0, +) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Datos de iCloudy en este Mac").font(.headline)
                    Text(measuring ? L("Midiendo…") : L("\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) en total. Tus archivos descargados no están aquí: viven donde tú los guardaste."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Abrir carpeta") { NSWorkspace.shared.activateFileViewerSelecting([LocalStore.directory]) }
            }.padding(Layout.margin)
            Divider()
            List(Maintenance.Kind.allCases) { kind in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kind.title).fontWeight(.medium)
                        Text(kind.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text(sizes[kind].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Button("Vaciar") {
                        if kind.needsConfirmation { confirming = kind } else { clear(kind) }
                    }.disabled((sizes[kind] ?? 0) == 0 && kind != .spotlight)
                }.padding(.vertical, 4)
            }
            Divider()
            HStack {
                if let failure { Text(failure).font(.caption).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Vaciar todo lo recreable") { for kind in Maintenance.Kind.allCases where !kind.needsConfirmation { clear(kind) } }
            }.padding(Layout.margin)
        }
        .task { await measure() }
        .confirmationDialog(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible) {
            Button("Vaciar", role: .destructive) { if let confirming { clear(confirming) }; confirming = nil }
            Button("Cancelar", role: .cancel) { confirming = nil }
        } message: { Text(confirming?.detail ?? "") }
    }

    private func measure() async {
        measuring = true
        let measured = (try? await blockingIO {
            Dictionary(uniqueKeysWithValues: Maintenance.Kind.allCases.map { ($0, Maintenance.size(of: $0)) })
        }) ?? [:]
        sizes = measured
        measuring = false
    }
    private func clear(_ kind: Maintenance.Kind) {
        failure = nil
        do { try model.clearMaintenance(kind) } catch { failure = error.localizedDescription }
        Task { await measure() }
    }
}
