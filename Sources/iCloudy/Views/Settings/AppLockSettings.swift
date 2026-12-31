import SwiftUI

/// «Bloquear iCloudy» in Configuración: on or off, when it locks, and what it does and does not protect.
struct AppLockSettings: View {
    @Bindable var lock: AppLock
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        let unavailable = lock.unavailableReason
        Form {
            Section {
                Toggle("Bloquear iCloudy", isOn: Binding(get: { lock.enabled }, set: { on in
                    problem = nil
                    working = true
                    Task {
                        // Turning it on asks once, so nobody locks iCloudy with a check they cannot pass; turning it
                        // off asks as well, so it takes the owner to remove it.
                        if case .failed(let message) = await (on ? lock.enable() : lock.turnOff()) { problem = message }
                        working = false
                    }
                }))
                .disabled(working || (unavailable != nil && !lock.enabled))
                Text("Pide Touch ID o la contraseña del Mac al abrir iCloudy y cuando se cumpla lo que elijas abajo. Mientras está bloqueado, la ventana y el menú no muestran archivos ni cuentas, y los enlaces, Atajos, AppleScript, Servicios y la línea de órdenes no hacen nada hasta desbloquear. Las transferencias y los reflejos siguen en marcha en segundo plano.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let unavailable, !lock.enabled {
                    Label(unavailable, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem { Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
            Section("Cuándo se bloquea") {
                LabeledContent("Al abrir iCloudy") { Text("Siempre").foregroundStyle(.secondary) }
                Picker("Tras un tiempo sin usarlo", selection: $lock.idleMinutes) {
                    ForEach(AppLock.idleChoices, id: \.self) { minutes in
                        Text(Self.title(minutes)).tag(minutes)
                    }
                }
                Toggle("Al bloquear la pantalla o dormir el Mac", isOn: $lock.lockOnScreenLock)
                Toggle("Pedirlo también antes de usar la contraseña guardada de una bóveda", isOn: $lock.protectsVaults)
            }.disabled(!lock.enabled)
            Section {
                Text("Es un bloqueo de la interfaz: los archivos descargados, las copias sin conexión y las credenciales del Llavero no se cifran de nuevo, y la extensión del Finder sigue funcionando. iCloudy no ve ni guarda la contraseña del Mac: la comprueba macOS.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.formStyle(.grouped)
    }

    static func title(_ minutes: Int) -> String {
        switch minutes {
        case 0: return L("Nunca")
        case 1: return L("1 minuto")
        case 60: return L("1 hora")
        default: return L("\(minutes) minutos")
        }
    }
}
