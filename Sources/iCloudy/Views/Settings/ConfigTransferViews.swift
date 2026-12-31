import SwiftUI
import AppKit

/// The «Importar y exportar» tab of the settings.
struct ConfigTransferSettings: View {
    @Bindable var model: AppModel
    @State private var sheet: ConfigTransferSheet?

    var body: some View {
        Form {
            Section("rclone") {
                LabeledContent("Remotos de rclone") { Button("Importar…") { sheet = .rclone } }
                Text("Lee tu rclone.conf y convierte en cuentas de iCloudy los remotos WebDAV, SFTP, FTP, S3 y Azure, con sus contraseñas. Los de Google Drive, OneDrive, Dropbox, Box y pCloud se conectan con el inicio de sesión de iCloudy. Nada se guarda hasta que lo confirmas.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Configuración de iCloudy") {
                LabeledContent("Copia de la configuración") {
                    HStack {
                        Button("Exportar…") { sheet = .export }
                        Button("Importar…") { sheet = .importArchive }
                    }
                }
                Text("Un archivo con las cuentas, los reflejos, los trabajos, los favoritos, las búsquedas guardadas y los ajustes, para llevarlo a otro Mac. Las contraseñas y los tokens solo van si lo pides, cifrados con una contraseña tuya.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.formStyle(.grouped)
        .sheet(item: $sheet) { kind in ConfigTransferView(model: model, kind: kind) }
    }
}

/// Whichever of the three sheets was asked for.
struct ConfigTransferView: View {
    @Bindable var model: AppModel
    let kind: ConfigTransferSheet
    var body: some View {
        switch kind {
        case .rclone: RcloneImportView(model: model)
        case .export: ConfigExportView(model: model)
        case .importArchive: ConfigImportView(model: model)
        }
    }
}

// MARK: - rclone

struct RcloneImportView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var prompts = LoginPrompts.shared
    @State private var items: [RcloneImportItem] = []
    @State private var chosen: Set<String> = []
    @State private var source: URL?
    @State private var verify = true
    @State private var plainFTPAccepted = false
    @State private var problem: String?
    @State private var working = false
    @State private var result: AppModel.RcloneImportResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Importar de rclone").font(.title2.bold())
            HStack {
                Text(source.map { L("Leído de \($0.path)") } ?? L("iCloudy no puede leer ~/.config/rclone sin tu permiso. Elige el archivo para darlo."))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                Spacer()
                Button(source == nil ? L("Elegir rclone.conf…") : L("Elegir otro…")) { pickConfig() }.disabled(working)
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if let result { summary(result) } else if !items.isEmpty {
                List(items) { item in row(item) }.frame(minHeight: 260)
                Toggle("Comprobar cada conexión antes de guardarla", isOn: $verify)
                Text(verify ? L("Como al añadir una nube a mano: si el servidor rechaza la contraseña, no se guarda nada de ese remoto. SFTP te pedirá confiar en la clave del servidor si rclone no la tenía fijada.")
                            : L("Se guardan sin conectar y sin comprobar. Los SFTP sin clave del servidor fijada en rclone se comprueban igualmente: sin ella no se podrían usar."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                // As in the FTP form: never the result of leaving the sheet as it was. Unticked, those remotes are
                // refused with the reason and the others go in.
                if items.contains(where: { chosen.contains($0.id) && $0.signIn?.sendsInTheClearOverInternet == true }) {
                    Toggle("Este servidor está fuera de mi red y no admite FTPS: acepto que la contraseña y los archivos viajen sin cifrar.", isOn: $plainFTPAccepted)
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            } else if problem == nil, source != nil {
                Text("No hay remotos que mostrar.").foregroundStyle(.secondary)
            }
            if let error = model.ui.connectionError, result == nil { Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red) }
            HStack {
                if working { ProgressView().controlSize(.small); Text("Conectando…").font(.caption) }
                Spacer()
                Button(result == nil ? L("Cancelar") : L("Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                if result == nil {
                    Button("Importar \(chosen.count)") { Task { await importChosen() } }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(chosen.isEmpty || working)
                }
            }
        }
        .padding(24).frame(width: 600, height: 560)
        .onAppear { model.ui.connectionError = nil; load(RcloneConfig.defaultURL, quietly: true) }
        .alert("¿Confías en este servidor?", isPresented: Binding(get: { prompts.hostKey != nil }, set: { if !$0 { prompts.answerHostKey(false) } }),
               presenting: prompts.hostKey) { _ in
            Button("Confiar y conectar") { prompts.answerHostKey(true) }
            Button("Cancelar", role: .cancel) { prompts.answerHostKey(false) }
        } message: { question in
            Text("Es la primera vez que iCloudy se conecta a \(question.server). El servidor se identifica con esta clave \(question.keyType):\n\n\(question.fingerprint)\n\nCompárala con la huella que da el propio servidor (por ejemplo, «ssh-keygen -lf» sobre su clave pública) y confía solo si coincide. Hasta que no aceptes, no se envía la contraseña ni la clave.")
        }
        .alert("¿Es esta tu cuenta?", isPresented: Binding(get: { prompts.account != nil }, set: { if !$0 { prompts.answerAccount(false) } }),
               presenting: prompts.account) { _ in
            Button("Conectar") { prompts.answerAccount(true) }
            Button("No es mía", role: .cancel) { prompts.answerAccount(false) }
        } message: { question in
            Text("\(question.service) ha devuelto la cuenta «\(question.email)». Conéctala solo si es la que acabas de autorizar en el navegador.")
        }
        .onDisappear { prompts.answerHostKey(false); prompts.answerAccount(false) }
    }

    @ViewBuilder private func row(_ item: RcloneImportItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if item.signIn != nil {
                Toggle("", isOn: Binding(get: { chosen.contains(item.id) }, set: { if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) } }))
                    .labelsHidden().toggleStyle(.checkbox)
            } else {
                Image(systemName: status(item).symbol).foregroundStyle(status(item).color).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: item.name).fontWeight(.medium)
                    Text(verbatim: item.type).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: description(item)).font(.caption).foregroundStyle(item.signIn == nil ? .secondary : .primary).fixedSize(horizontal: false, vertical: true)
                ForEach(item.notes, id: \.self) { note in
                    Text(verbatim: "· " + note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            switch item.outcome {
            case .signIn(let cloud):
                Button("Iniciar sesión") { Task { await model.connect(cloud: cloud) } }.controlSize(.small).disabled(model.ui.connecting || working)
            case .needsFile(let pending):
                Button("Elegir archivo…") { pick(pending, for: item) }.controlSize(.small).disabled(working)
            default: EmptyView()
            }
        }.padding(.vertical, 3)
    }

    private func status(_ item: RcloneImportItem) -> (symbol: String, color: Color) {
        switch item.outcome {
        case .ready: return ("checkmark.circle", .green)
        case .needsFile: return ("doc.badge.ellipsis", .orange)
        case .signIn: return ("person.crop.circle.badge.questionmark", .blue)
        case .skipped: return ("minus.circle", .secondary)
        }
    }

    private func description(_ item: RcloneImportItem) -> String {
        switch item.outcome {
        case .ready(let signIn): return L("Se creará una cuenta \(signIn.cloud.title): \(signIn.summary)")
        case .needsFile(let pending): return L("Falta leer \(pending.path): elígelo para poder importarlo.")
        case .signIn(let cloud): return L("Necesita iniciar sesión en \(cloud.title) desde iCloudy.")
        case .skipped(let reason): return L("No se importa: \(reason)")
        }
    }

    /// Reads a file the sandbox may refuse; `~` is the person's real home, not the app's container.
    static func readFile(_ path: String) -> String? {
        let home = RcloneConfig.defaultURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let expanded = path.hasPrefix("~/") ? home + path.dropFirst(1) : path
        return try? String(contentsOfFile: expanded, encoding: .utf8)
    }

    private func load(_ url: URL, quietly: Bool = false) {
        let text: String
        do { text = try String(contentsOf: url, encoding: .utf8) }
        catch {
            // Under the sandbox the default path is not readable until the person picks it; that is not an error.
            if !quietly { problem = error.localizedDescription }
            return
        }
        do {
            let remotes = try RcloneConfig.parse(text)
            items = RcloneImport.plan(remotes, existing: model.accounts, readFile: Self.readFile)
            chosen = Set(items.filter(\.selectedByDefault).map(\.id))
            source = url; problem = nil; result = nil; plainFTPAccepted = false
        } catch {
            items = []; chosen = []; source = url
            problem = error.localizedDescription
        }
    }

    private func pickConfig() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.showsHiddenFiles = true
        panel.message = L("Elige el archivo rclone.conf. Suele estar en ~/.config/rclone.")
        panel.directoryURL = RcloneConfig.defaultURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    /// The SSH key or the AWS credentials a remote needs, picked by the person so the sandbox lets iCloudy read it.
    private func pick(_ pending: RcloneImportItem.Pending, for item: RcloneImportItem) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.showsHiddenFiles = true
        panel.message = L("Elige \(pending.path) para el remoto «\(item.name)».")
        let home = RcloneConfig.defaultURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if case .awsProfile = pending { panel.directoryURL = home.appendingPathComponent(".aws") }
        else { panel.directoryURL = URL(fileURLWithPath: pending.path.hasPrefix("~/") ? home.path + pending.path.dropFirst(1) : pending.path).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8),
              let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].outcome = RcloneImport.resolve(pending, with: text)
        items[index].existingAccountID = RcloneImport.existingID(for: items[index], existing: model.accounts)
        if items[index].selectedByDefault { chosen.insert(item.id) }
    }

    private func importChosen() async {
        working = true
        defer { working = false }
        result = await model.importRclone(items.filter { chosen.contains($0.id) }, verify: verify, allowPlaintextFTP: plainFTPAccepted)
    }

    @ViewBuilder private func summary(_ result: AppModel.RcloneImportResult) -> some View {
        List {
            if !result.added.isEmpty {
                Section("Importadas") {
                    ForEach(result.added, id: \.self) { name in
                        Label(result.unverified.contains(name) ? L("\(name) · sin comprobar") : name, systemImage: "checkmark.circle").foregroundStyle(.green)
                    }
                }
            }
            if !result.failed.isEmpty {
                Section("No se importaron") {
                    ForEach(result.failed.keys.sorted(), id: \.self) { name in
                        VStack(alignment: .leading) {
                            Text(verbatim: name).fontWeight(.medium)
                            Text(verbatim: result.failed[name] ?? "").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Export

struct ConfigExportView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var options = ConfigurationExportOptions()
    @State private var confirmation = ""
    @State private var working = false
    @State private var problem: String?
    @State private var saved: URL?

    private var passphraseReady: Bool { !options.includeSecrets || (options.passphrase.count >= 8 && options.passphrase == confirmation) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Exportar la configuración").font(.title2.bold())
            Text("\(model.accounts.filter { !$0.isDemo && !$0.isCryptomatorVault }.count) cuentas, \(model.mirrors.mirrors.count) reflejos, \(model.jobs.jobs.count) trabajos, \(model.favorites.count) favoritos y \(model.savedSearches.items.count) búsquedas guardadas.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Incluir los ajustes", isOn: $options.includeSettings)
            Toggle("Incluir las líneas base de los reflejos", isOn: $options.includeBaselines)
            Text("Sin ellas, la primera sincronización en el otro Mac compara los dos lados desde cero, que es lo seguro si allí la carpeta no tiene exactamente lo mismo.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Incluir las contraseñas y los tokens", isOn: $options.includeSecrets)
            if options.includeSecrets {
                SecureField("Contraseña del archivo (8 caracteres o más)", text: $options.passphrase).textFieldStyle(.roundedBorder)
                SecureField("Repite la contraseña", text: $confirmation).textFieldStyle(.roundedBorder)
                Text("Se cifran con AES-256-GCM y una clave derivada de esta contraseña con scrypt. Sin ella no se pueden recuperar: iCloudy no la guarda.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Sin ellas, las cuentas llegan al otro Mac pidiendo iniciar sesión otra vez.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if let saved {
                Label { Text("Guardado en \(saved.path)") } icon: { Image(systemName: "checkmark.circle") }
                    .foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack {
                if working { ProgressView().controlSize(.small); Text("Preparando el archivo…").font(.caption) }
                Spacer()
                Button(saved == nil ? L("Cancelar") : L("Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button("Exportar…") { Task { await export() } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(working || !passphraseReady)
            }
        }.padding(24).frame(width: 480, height: 470)
    }

    private func export() async {
        problem = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "iCloudy-\(Date().formatted(.iso8601.year().month().day())).icloudy-config"
        panel.message = L("El archivo contiene direcciones y usuarios de tus nubes; guárdalo donde lo guardarías todo eso.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        working = true
        defer { working = false }
        do {
            let data = try await model.exportConfiguration(options)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            saved = url
            options.passphrase = ""; confirmation = ""
        } catch { problem = error.localizedDescription }
    }
}

// MARK: - Import

struct ConfigImportView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var archive: ConfigurationArchive?
    @State private var passphrase = ""
    @State private var plan: ConfigurationImportPlan?
    @State private var applySettings = false
    @State private var working = false
    @State private var problem: String?
    @State private var result: ConfigurationImportResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Importar una configuración").font(.title2.bold())
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if let result { summary(result) }
            else if let plan { review(plan) }
            else if let archive, archive.secrets != nil { unlock }
            else {
                Text("Elige un archivo exportado desde iCloudy. Antes de añadir nada verás lo que trae y lo que ya tienes.").foregroundStyle(.secondary)
                Button("Elegir archivo…") { pick() }
            }
            Spacer(minLength: 0)
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(result == nil ? L("Cancelar") : L("Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                if let plan, result == nil {
                    Button("Importar") { result = model.applyConfigurationImport(plan, settings: applySettings) }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(plan.isEmpty)
                }
            }
        }.padding(24).frame(width: 600, height: 560)
    }

    private var unlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("El archivo trae las contraseñas y los tokens cifrados. Escribe la contraseña con la que se exportó.").fixedSize(horizontal: false, vertical: true)
            SecureField("Contraseña del archivo", text: $passphrase).textFieldStyle(.roundedBorder).onSubmit { Task { await open() } }
            HStack {
                Button("Abrir") { Task { await open() } }.disabled(passphrase.isEmpty || working)
                Button("Importar sin las credenciales") { if let archive { plan = model.configurationImportPlan(archive, secrets: nil) } }.disabled(working)
            }
            Text("Sin ellas, las cuentas llegan pidiendo iniciar sesión otra vez.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func review(_ plan: ConfigurationImportPlan) -> some View {
        List {
            Section("Cuentas") {
                if plan.accounts.isEmpty { Text("Ninguna").foregroundStyle(.secondary) }
                ForEach(plan.accounts) { item in
                    line(item.entry.account.cloud.title + " · " + item.entry.account.email,
                         item.duplicate ? L("Ya está en este Mac: se deja como está.") : item.needsSignIn ? L("Se añade pidiendo iniciar sesión.") : L("Se añade."),
                         skipped: item.duplicate)
                }
            }
            Section("Reflejos") {
                if plan.mirrors.isEmpty { Text("Ninguno").foregroundStyle(.secondary) }
                ForEach(plan.mirrors) { item in
                    line(item.mirror.localURL.path + " ⇄ " + item.mirror.remoteName,
                         item.duplicate ? L("Esa carpeta ya se refleja aquí: se deja como está.") : item.note.map { L("Llega en pausa: \($0)") } ?? L("Se añade y empieza a sincronizar."),
                         skipped: item.duplicate)
                }
            }
            Section("Otros") {
                line(L("Trabajos guardados"), counts(plan.jobs.map(\.duplicate)), skipped: false)
                line(L("Favoritos"), counts(plan.favorites.map(\.duplicate)), skipped: false)
                line(L("Búsquedas guardadas"), counts(plan.savedSearches.map(\.duplicate)), skipped: false)
            }
            if !plan.settings.isEmpty {
                Section("Ajustes") {
                    Toggle("Aplicar también \(plan.settings.count) ajustes distintos de los de este Mac", isOn: $applySettings)
                    Text("Algunos se notan al volver a abrir iCloudy.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func line(_ title: String, _ detail: String, skipped: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).lineLimit(1).truncationMode(.middle).foregroundStyle(skipped ? .secondary : .primary)
            Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func counts(_ duplicates: [Bool]) -> String {
        let new = duplicates.filter { !$0 }.count
        return L("\(new) nuevos, \(duplicates.count - new) que ya estaban")
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.message = L("Elige el archivo de configuración exportado desde iCloudy.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        problem = nil
        do {
            let decoded = try ConfigurationArchive.decode(try Data(contentsOf: url))
            archive = decoded
            if decoded.secrets == nil { plan = model.configurationImportPlan(decoded, secrets: nil) }
        } catch { problem = error.localizedDescription }
    }

    private func open() async {
        guard let archive else { return }
        working = true
        defer { working = false }
        problem = nil
        do {
            let secrets = try await AppModel.openSecrets(of: archive, passphrase: passphrase)
            passphrase = ""
            plan = model.configurationImportPlan(archive, secrets: secrets)
        } catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func summary(_ result: ConfigurationImportResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("\(result.accounts) cuentas, \(result.mirrors) reflejos, \(result.jobs) trabajos, \(result.favorites) favoritos, \(result.savedSearches) búsquedas y \(result.settings) ajustes añadidos.")
            } icon: { Image(systemName: "checkmark.circle") }
                .foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
            if result.needingSignIn > 0 { Text("\(result.needingSignIn) cuentas esperan a que vuelvas a iniciar sesión en ellas desde la barra lateral.").fixedSize(horizontal: false, vertical: true) }
            if result.pausedMirrors > 0 { Text("\(result.pausedMirrors) reflejos llegan en pausa; el motivo está en cada uno.").fixedSize(horizontal: false, vertical: true) }
            ForEach(result.failures, id: \.self) { failure in Text(verbatim: failure).font(.caption).foregroundStyle(.red) }
        }
    }
}
