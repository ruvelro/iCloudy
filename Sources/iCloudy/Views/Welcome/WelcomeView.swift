import SwiftUI
import AppKit

/// What the window shows on a Mac with no account: what iCloudy is for, every kind of cloud it connects to, grouped,
/// each one starting the same flow as «Añadir cuenta», the demo, and where the data goes (nowhere but the service).
struct WelcomeView: View {
    let model: AppModel

    /// One tile: a cloud, or iCloud Drive, which is a flavour of volume with its own way in.
    struct Choice: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let tint: Color
        let start: @MainActor (AppModel) -> Void
    }
    struct CloudGroup: Identifiable {
        let id: String
        let title: String
        let choices: [Choice]
    }

    private static func cloud(_ cloud: Cloud, _ title: String, _ subtitle: String, _ symbol: String) -> Choice {
        Choice(id: cloud.rawValue, title: title, subtitle: subtitle, symbol: symbol, tint: ConnectView.tint(cloud)) { $0.beginConnecting(cloud) }
    }

    /// The clouds as the welcome groups them. The symbols and colours are the connect sheet's.
    static var groups: [CloudGroup] {
        [
            CloudGroup(id: "personal", title: L("Nubes personales"), choices: [
                cloud(.google, L("Google Drive"), L("Con tu cuenta de Google"), "externaldrive"),
                cloud(.microsoft, L("OneDrive"), L("Personal o Microsoft 365"), "cloud.fill"),
                cloud(.dropbox, L("Dropbox"), L("Personal o de equipo"), "shippingbox"),
                cloud(.box, L("Box"), L("Personal o de empresa"), "square.stack.3d.up"),
                cloud(.pcloud, L("pCloud"), L("Europa o Estados Unidos"), "cloud.circle"),
                Choice(id: "icloud", title: L("iCloud Drive"), subtitle: L("La carpeta de este Mac"), symbol: "icloud", tint: .blue) { model in
                    Task { await model.connectICloudDrive() }
                },
            ]),
            CloudGroup(id: "servers", title: L("Servidores y NAS"), choices: [
                cloud(.webdav, L("WebDAV o Nextcloud"), L("Nextcloud, ownCloud, Synology…"), "server.rack"),
                cloud(.sftp, L("SFTP"), L("Servidores SSH y NAS"), "lock.rectangle.stack"),
                cloud(.ftp, L("FTP"), L("FTP y FTPS"), "arrow.up.arrow.down.square"),
                cloud(.volume, L("Volúmenes"), L("SMB, discos y carpetas"), "externaldrive.connected.to.line.below"),
            ]),
            CloudGroup(id: "storage", title: L("Almacenamiento de objetos"), choices: [
                cloud(.s3, L("S3"), L("Amazon, B2, Wasabi, R2, MinIO…"), "cylinder.split.1x2"),
                cloud(.azure, L("Azure Blob Storage"), L("Clave de cuenta o token SAS"), "square.stack.3d.down.right"),
            ]),
            CloudGroup(id: "experimental", title: L("Experimentales"), choices: [
                cloud(.mega, L("Mega"), L("Cifrado de extremo a extremo"), "lock.icloud"),
                cloud(.o2, L("O2 Cloud"), L("Con tu móvil o tu NIF"), "antenna.radiowaves.left.and.right"),
                cloud(.telegram, L("Telegram"), L("Un canal privado tuyo, con un bot que creas en BotFather"), "paperplane"),
            ]),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "cloud.fill").font(.system(size: 38)).foregroundStyle(.tint).accessibilityHidden(true)
                    Text("Te damos la bienvenida a iCloudy").font(.system(size: 28, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Todas tus nubes en una sola ventana del Mac: explora, mueve y sincroniza archivos entre servicios, servidores y discos, sin descargar nada que no elijas.")
                        .font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Elige dónde están tus archivos para empezar.").foregroundStyle(.secondary)
                }
                ForEach(Self.groups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10)], spacing: 10) {
                            ForEach(group.choices) { choice in tile(choice) }
                        }
                    }
                }
                HStack(spacing: 18) {
                    Menu {
                        ForEach(ServerPreset.all) { preset in
                            Button(preset.title + " · " + preset.cloud.title) { model.beginConnecting(preset) }
                        }
                    } label: { Label("Más servidores", systemImage: "list.bullet") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("Servicios con la dirección ya puesta: Hetzner, Koofr, Backblaze…")
                    Button { model.enableDemo() } label: { Label("Probar con la cuenta de demostración", systemImage: "testtube.2") }
                        .buttonStyle(.link)
                        .help("Archivos de ejemplo en este Mac, sin iniciar sesión ni enviar nada a Internet")
                    ForEach(WelcomeHooks.actions) { extra in
                        Button { extra.action(model) } label: { Label(extra.title, systemImage: extra.symbol) }.buttonStyle(.link)
                    }
                    Spacer(minLength: 0)
                }.disabled(model.ui.connecting)
                if model.ui.connecting {
                    HStack { ProgressView().controlSize(.small); Text("Esperando el inicio de sesión en el navegador…").font(.caption) }
                }
                if let error = model.ui.connectionError, model.ui.serverLogin == nil, !model.ui.showConnect {
                    Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                Label("Sin servidores intermedios: iCloudy habla directamente con cada servicio desde este Mac, y las contraseñas y los permisos se guardan en tu Llavero.", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(36).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("iCloudy")
        .modifier(ConnectFlowSheets(model: model, active: !model.ui.showConnect))
    }

    private func tile(_ choice: Choice) -> some View {
        Button { choice.start(model) } label: {
            HStack(spacing: 12) {
                Image(systemName: choice.symbol).font(.title2).foregroundStyle(choice.tint).frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: choice.title).font(.headline).lineLimit(1)
                    Text(verbatim: choice.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        }
        .buttonStyle(.plain).disabled(model.ui.connecting)
        .accessibilityLabel(Text(verbatim: L("Conectar \(choice.title)")))
        .accessibilityHint(Text(verbatim: choice.subtitle))
    }
}

/// The two or three things worth knowing once the first cloud is connected, offered once, above the files.
struct NextStepsBanner: View {
    let model: AppModel
    let showFavourites: () -> Void
    @AppStorage(Prefs.menuBar) private var menuBar = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Tu primera nube ya está conectada. Algunas ideas para seguir:", systemImage: "sparkles").font(.callout.weight(.semibold))
                Spacer()
                Button { withAnimation(Motion.quick) { model.onboarding.dismissNextSteps() } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("No volver a mostrar").accessibilityLabel("Cerrar las sugerencias")
            }
            HStack(alignment: .top, spacing: 12) {
                step("star", "Favoritos", "Con el botón derecho en una carpeta, «Añadir a favoritos». Se abren desde la barra lateral y con ⌃1…⌃9.") {
                    Button("Ver favoritos", action: showFavourites).controlSize(.small)
                }
                step("arrow.triangle.2.circlepath", "Reflejos", "Con el botón derecho en una carpeta de la nube, «Reflejar una carpeta local aquí…» la mantiene al día con una del Mac.") {
                    EmptyView()
                }
                step("menubar.rectangle", "Barra de menús", "Las transferencias y los atajos, a un clic aunque la ventana esté cerrada.") {
                    Toggle("Mostrar el icono", isOn: $menuBar).toggleStyle(.checkbox).controlSize(.small)
                        .onChange(of: menuBar) { DockIcon.apply() }
                }
            }
        }
        .padding(.horizontal, Layout.margin).padding(.vertical, 12)
        .background(Color.accentColor.opacity(0.08))
        .accessibilityElement(children: .contain)
    }

    private func step<Extra: View>(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey,
                                   @ViewBuilder extra: () -> Extra) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.caption.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            extra()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
