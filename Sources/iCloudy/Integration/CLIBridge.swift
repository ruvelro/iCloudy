import Foundation
import AppKit
import iCloudyCommandWire

/// The app's side of the `icloudy` command-line companion (`Sources/iCloudyCLI`). A request arrives as an
/// `icloudy://cli` link; the app connects back to the port it names, on this Mac only, and answers in frames.
///
/// Any program can open a link, so a request is answered only when it is signed with the token this app handed out to
/// a companion the person approved (`icloudy pair` shows the question in the app), recently, and only once. Without
/// that, nothing is read, listed or sent: the companion is told to pair, and that is all. A token can be withdrawn by
/// pairing again. The token itself never appears in a link (see `CLIRequest`).
@MainActor
final class CLIBridge {
    static let shared = CLIBridge()
    /// Where the token lived, in the preferences, up to 0.9. Read once more, moved to the Keychain, removed.
    static let legacyTokenKey = "cliToken"
    /// The token's entry in the Keychain, next to the account credentials.
    static let tokenKey = "cli.pairingToken"
    /// After a refused pairing, further requests to pair are ignored for this long, so a page that opens
    /// `icloudy://cli?cmd=pair` in a loop cannot keep a dialog in front of the person.
    static let pairingCooldown: TimeInterval = 30
    /// The largest file a companion may hand over; anything bigger goes through the window, which streams it.
    static let uploadLimit: Int64 = 10_000_000_000
    /// What an upload must leave free on this Mac's disk.
    static let diskMargin: Int64 = 1_000_000_000

    /// Asks the person whether to let a companion in. Tests answer for them.
    var approve: @MainActor (String) async -> Bool = { question in
        NSApp?.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("¿Permitir la línea de órdenes?")
        alert.informativeText = question
        alert.addButton(withTitle: L("Permitir"))
        alert.addButton(withTitle: L("No permitir"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    /// Where the bytes a companion uploads are kept until the queue sends them; cleared with the clipboard's.
    var inbox = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("iCloudy/Pasteboard", isDirectory: true)
    /// The clock that judges a request's timestamp and the pause after a refusal. Tests move it.
    var now: () -> Date = { Date() }
    /// Free bytes on the volume of a folder, nil when unknown. Tests set it.
    var freeSpace: (URL) -> Int64? = { TransferPlanner.freeSpace(at: $0) }

    /// True while the pairing question is on screen: a second request to pair is not another dialog.
    private var pairingPending = false
    private var refusedAt: Date?
    /// The nonce of every signed request answered while its timestamp could still pass for fresh.
    private var answered: [String: Date] = [:]
    private let dates = ISO8601DateFormatter()

    /// The paired companion's token. The first read after an update moves a token kept in the preferences into the
    /// Keychain and deletes it there; if the Keychain refuses, it keeps working from where it was and moves later.
    private var token: String? {
        if let legacy = Prefs.defaults.string(forKey: Self.legacyTokenKey) {
            if (try? Vault.save(legacy, key: Self.tokenKey)) != nil { Prefs.defaults.removeObject(forKey: Self.legacyTokenKey) }
            return legacy
        }
        return try? Vault.read(String.self, key: Self.tokenKey)
    }
    private func store(_ token: String) throws {
        try Vault.save(token, key: Self.tokenKey)
        Prefs.defaults.removeObject(forKey: Self.legacyTokenKey)
    }

    /// Compares without stopping at the first difference, so the time taken says nothing about the token.
    nonisolated static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func connect(_ port: UInt16) async -> RawSocket? {
        guard let socket = try? RawSocket(host: "127.0.0.1", port: port, timeout: 120) else { return nil }
        do { try await socket.connect() } catch { socket.close(); return nil }
        return socket
    }

    func handle(_ request: CLIRequest, model: AppModel) async {
        let pairing = request.command == "pair"
        if pairing {
            // Set before the first suspension: the link that arrives while the dialog is up finds it taken.
            guard !pairingPending, refusedAt.map({ now().timeIntervalSince($0) >= Self.pairingCooldown }) ?? true else { return }
            pairingPending = true
        }
        defer { if pairing { pairingPending = false } }
        guard let socket = await connect(request.port) else { return } // nobody is waiting on that port: there is no one to answer
        defer { socket.close() }
        let nonce = request.nonce
        func reply(_ message: CLIMessage) async throws { try await socket.send(CLIFrame.message(message).encoded()) }
        do {
            // Locked, nothing is listed, sent, run or paired: the dialog to pair would itself show over the lock.
            if model.appLock.refuses() {
                try await reply(CLIMessage(nonce: nonce, ok: false, error: AppLockError.locked.localizedDescription))
                return
            }
            if pairing {
                try await reply(try await pair(nonce: nonce))
                return
            }
            if let refusal = refusal(of: request) {
                try await reply(CLIMessage(nonce: nonce, ok: false, error: refusal))
                return
            }
            try await run(request, model: model, socket: socket, reply: reply)
        } catch {
            try? await reply(CLIMessage(nonce: nonce, ok: false, error: error.localizedDescription))
        }
    }

    /// Why a request may not run, or nil when it may: signed with the token, recently, and not seen before. The nonce
    /// is remembered only once the signature holds, so links from anyone else cannot fill the memory.
    func refusal(of request: CLIRequest) -> String? {
        guard let expected = token, request.isSigned(with: expected) else {
            return L("Esta línea de órdenes no está autorizada. Ejecuta «icloudy pair» y acepta en iCloudy.")
        }
        let now = now()
        guard request.isFresh(at: now) else {
            return L("La petición de la línea de órdenes llegó fuera de tiempo. Comprueba la hora del Mac y vuelve a intentarlo.")
        }
        answered = answered.filter { now.timeIntervalSince($0.value) <= 2 * CLIRequest.freshness }
        guard answered[request.nonce] == nil else { return L("Esa petición de la línea de órdenes ya se atendió.") }
        answered[request.nonce] = now
        return nil
    }

    /// A companion older than this app: it would otherwise wait in silence for an answer that never comes.
    func refuseOutdated(port: UInt16, nonce: String) async {
        guard let socket = await connect(port) else { return }
        defer { socket.close() }
        let message = CLIMessage(nonce: nonce, ok: false, error: L("Esta copia de «icloudy» es de otra versión de iCloudy. Usa la que va dentro de la app, en iCloudy.app/Contents/Helpers/icloudy."))
        try? await socket.send(CLIFrame.message(message).encoded())
    }

    private func pair(nonce: String) async throws -> CLIMessage {
        let question = L("Un programa de este Mac pide usar iCloudy desde la línea de órdenes: listar, buscar, descargar y subir archivos de tus cuentas. Permítelo solo si acabas de ejecutar «icloudy pair».")
        guard await approve(question) else {
            refusedAt = now()
            return CLIMessage(nonce: nonce, ok: false, error: L("No se ha permitido el acceso."))
        }
        refusedAt = nil
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw CloudError.message(L("No se pudo generar el token.")) }
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        // A new pairing retires the token of every companion paired before.
        try store(fresh)
        return CLIMessage(nonce: nonce, ok: true, lines: [L("Línea de órdenes autorizada.")], token: fresh)
    }

    /// Refuses an upload larger than the limit or than what this Mac's disk can hold with room to spare, before a
    /// byte of it is written.
    func checkRoom(for size: Int64) throws {
        guard size <= Self.uploadLimit else {
            throw CloudError.refused(L("La línea de órdenes no sube archivos de más de 10 GB. Súbelo desde la ventana de iCloudy."))
        }
        if let free = freeSpace(inbox), size > free - Self.diskMargin {
            throw CloudError.quota(L("No hay espacio suficiente en este Mac para preparar esa subida."))
        }
    }

    private func place(_ argument: String?, model: AppModel) throws -> (Account, String) {
        guard let argument, let place = CLIPlace(argument) else { throw CloudError.message(L("Indica un lugar como cuenta:/ruta.")) }
        return (try model.account(named: place.account), place.path)
    }

    private func run(_ request: CLIRequest, model: AppModel, socket: RawSocket, reply: (CLIMessage) async throws -> Void) async throws {
        let nonce = request.nonce, arguments = request.arguments
        switch request.command {
        case "accounts":
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: model.accounts.map { "\($0.id)\t\(model.accountTitle($0))\t\($0.cloud.title)" }))
        case "ls":
            let (account, path) = try place(arguments.first, model: model)
            let items = try await model.automationList(account, path: path)
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: items.map { item in
                let size = item.isFolder ? "-" : (item.size.map(String.init) ?? "?")
                let date = item.modified.map(dates.string(from:)) ?? "-"
                return "\(size)\t\(date)\t\(item.name)\(item.isFolder ? "/" : "")"
            }))
        case "search":
            guard let term = arguments.first else { throw CloudError.message(L("Indica qué buscar.")) }
            let only = try arguments.dropFirst().first.map { try model.account(named: $0) }
            let hits = await model.automationSearch(term, in: only, limit: 500)
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: hits.map { hit in
                let title = model.accounts.first { $0.id == hit.accountID }.map(model.accountTitle) ?? hit.accountID
                return "\(title)\t\(hit.file.name)\(hit.file.isFolder ? "/" : "")"
            }))
        case "open":
            let (account, path) = try place(arguments.first, model: model)
            try await model.openLink(account: account, path: path.split(separator: "/").map(String.init), revealing: true)
            try await reply(CLIMessage(nonce: nonce, ok: true))
        case "jobs":
            try await jobs(arguments, model: model, nonce: nonce, reply: reply)
        case "get":
            let (account, path) = try place(arguments.first, model: model)
            guard let file = try await model.resolve(path: path, in: account).file, !file.isFolder else {
                throw CloudError.message(L("Indica un archivo, no una carpeta."))
            }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("icloudy-cli-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: scratch) }
            // Checked against the provider's size and checksum before a byte goes out, as any download.
            try await model.client(account).download(file: file, to: scratch)
            let size = Int64((try? scratch.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try await reply(CLIMessage(nonce: nonce, ok: true, name: file.name, size: size))
            let handle = try FileHandle(forReadingFrom: scratch)
            defer { try? handle.close() }
            while true {
                try Task.checkCancellation()
                let chunk = try await blockingIO { try handle.read(upToCount: 1024 * 1024) ?? Data() }
                if chunk.isEmpty { break }
                try await socket.send(CLIFrame.data(chunk).encoded())
            }
            try await socket.send(CLIFrame.end.encoded())
        case "put":
            guard arguments.count == 3, let size = Int64(arguments[2]), size >= 0 else { throw CloudError.message(L("Indica el archivo y el destino.")) }
            let name = FileNames.safe((arguments[1] as NSString).lastPathComponent)
            let (account, path) = try place(arguments.first, model: model)
            try checkRoom(for: size)
            let folder = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let local = folder.appendingPathComponent(name)
            // Until the queue holds the file, whatever goes wrong takes the folder with it.
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                guard FileManager.default.createFile(atPath: local.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CloudError.message(L("No se pudo preparar la subida."))
                }
                try await reply(CLIMessage(nonce: nonce, ok: true, awaitingUpload: true))
                let handle = try FileHandle(forWritingTo: local)
                defer { try? handle.close() }
                var received: Int64 = 0
                receiving: while true {
                    let (type, length) = try CLIFrame.header(try await socket.receive(exactly: 5))
                    switch try CLIFrame.decode(type: type, payload: length > 0 ? try await socket.receive(exactly: length) : Data()) {
                    case .data(let chunk):
                        received += Int64(chunk.count)
                        guard received <= size else { throw CloudError.message(L("Llegaron más bytes de los anunciados.")) }
                        try handle.write(contentsOf: chunk)
                    case .end: break receiving
                    case .message: throw CloudError.message(L("La línea de órdenes envió algo inesperado."))
                    }
                }
                guard received == size else { throw CloudError.message(L("La subida llegó incompleta desde la línea de órdenes.")) }
                try handle.close()
                try await model.automationUpload([local], to: account, path: path)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: [L("«\(name)» en cola hacia \(model.accountTitle(account)). Sigue la subida en el panel de transferencias.")]))
        default:
            throw CloudError.message(L("iCloudy no sabe hacer «\(request.command)» desde la línea de órdenes."))
        }
    }

    /// The saved transfer jobs and the folder mirrors: `jobs` lists both, saved jobs first, and `jobs run <nombre>`
    /// starts one by its name or its id. A saved job of that name wins over a mirror of the same name. A saved job
    /// that sends to the destination's trash what the source no longer has runs only with `--yes`: the companion
    /// cannot ask, and the check is here, not in the companion, so no other caller of the link skips it.
    private func jobs(_ arguments: [String], model: AppModel, nonce: String, reply: (CLIMessage) async throws -> Void) async throws {
        let mirrors = model.mirrors.mirrors
        let saved = model.jobs.jobs
        guard arguments.first == "run" else {
            let paused = L("en pausa"), running = L("en marcha")
            let jobLines = saved.map { job in
                [job.id.uuidString, job.name, job.destination.title].joined(separator: "\t") + (job.running ? "\t" + running : "")
            }
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: jobLines + mirrors.map { mirror in
                [mirror.id.uuidString, mirror.title, mirror.remoteName].joined(separator: "\t") + (mirror.paused ? "\t" + paused : "")
            }))
            return
        }
        let confirmed = arguments.contains("--yes")
        guard let name = arguments.dropFirst().first(where: { $0 != "--yes" }) else { throw CloudError.message(L("Indica qué reflejo ejecutar.")) }
        if let job = saved.first(where: { $0.id.uuidString.lowercased() == name.lowercased() }) ?? model.jobs.job(named: name) {
            guard confirmed || !job.options.deleteExtraneous else {
                throw CloudError.refused(L("«\(job.name)» envía a la papelera del destino lo que ya no está en el origen. Para ejecutarlo desde la línea de órdenes, añade --yes."))
            }
            try await model.runJob(id: job.id)
            try await reply(CLIMessage(nonce: nonce, ok: true, lines: [L("«\(job.name)» está en la cola.")]))
            return
        }
        let matches = mirrors.filter { $0.id.uuidString.lowercased() == name.lowercased() || $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }
        guard let mirror = matches.first else { throw CloudError.message(L("No hay ningún reflejo llamado «\(name)».")) }
        guard matches.count == 1 else { throw CloudError.message(L("Hay varios reflejos llamados «\(name)». Usa su identificador.")) }
        guard !mirror.paused else { throw CloudError.message(L("Ese reflejo está en pausa. Reanúdalo en iCloudy para sincronizarlo.")) }
        model.mirrors.syncNow(mirror.id)
        try await reply(CLIMessage(nonce: nonce, ok: true, lines: [L("Sincronizando «\(mirror.title)».")]))
    }
}
