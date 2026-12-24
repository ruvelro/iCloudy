import XCTest
import Network
@testable import iCloudy

/// Resumes a continuation exactly once across the listener's state callbacks.
private final class Ready: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func once(_ body: () -> Void) {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { body() }
    }
}

/// A minimal FTP server that speaks just enough of the protocol to exercise the real socket path: greeting,
/// authentication, FEAT, passive mode, MLSD, RETR and STOR. It runs in process, on the loopback interface.
final class FakeFTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-ftp")
    private let lock = NSLock()
    private var control: NWConnection?
    private var buffer = Data()
    private var dataListener: NWListener?
    private var dataConnection: NWConnection?
    private var pendingData: ((NWConnection) -> Void)?
    /// Uploads the server accepted, by path.
    private(set) var stored: [String: Data] = [:]
    private var files: [String: Data]
    private var listings: [String: String]
    private let stallRetrievals: Bool
    private(set) var commands: [String] = []
    /// Seconds to wait before answering a verb, to hold an operation open while another one is started.
    var replyDelays: [String: TimeInterval] = [:]
    /// The verb of the previous command, so RNTO is refused unless it comes straight after RNFR, as real servers do.
    private var previousVerb = ""
    /// What the last RNFR named, so RNTO moves an upload that is in `stored`.
    private var renameSource = ""
    /// Verbs whose next arrival closes the control connection without a reply, as a server that crashes or a network
    /// that drops at that moment would. Each entry fires once.
    private var dropOnArrival: [String] = []
    /// Closes the control connection once, after an upload has been received in full, instead of confirming it.
    private var dropInsteadOfConfirmingUpload = false
    func drop(on verb: String) { lock.withLock { dropOnArrival.append(verb) } }
    func dropInsteadOfConfirmingNextUpload() { lock.withLock { dropInsteadOfConfirmingUpload = true } }
    func count(_ verb: String) -> Int { log().filter { $0.split(separator: " ").first.map(String.init) == verb }.count }

    init(files: [String: Data], listings: [String: String], stallRetrievals: Bool = false) throws {
        self.stallRetrievals = stallRetrievals
        self.files = files; self.listings = listings
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let ready = Ready()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: ready.once { continuation.resume() }
                case .failed(let error): ready.once { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return listener.port?.rawValue ?? 0
    }
    func stop() {
        listener.cancel(); control?.cancel(); dataListener?.cancel(); dataConnection?.cancel()
    }
    func log() -> [String] { lock.withLock { commands } }
    func uploaded() -> [String: Data] { lock.withLock { stored } }
    /// What a server does to an idle client: closes the control connection without a word.
    func dropControl() { control?.cancel(); control = nil; buffer = Data() }
    /// The same, from a test: returns once the connection is closed on this side, so the client's next command meets
    /// a socket that is already dead instead of racing the close.
    func dropControlAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let connection = self.control else { continuation.resume(); return }
                self.control = nil; self.buffer = Data()
                let closed = Ready()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .cancelled, .failed: closed.once { continuation.resume() }
                    default: break
                    }
                }
                connection.cancel()
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        control = connection
        connection.start(queue: queue)
        send("220 iCloudy fake FTP\r\n")
        read()
    }
    private func send(_ text: String) {
        control?.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }
    private func send(_ text: String, after delay: TimeInterval) {
        guard delay > 0 else { send(text); return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.send(text) }
    }
    private func read() {
        control?.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, _ in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            while let index = self.buffer.firstIndex(of: 0x0A) {
                let raw = self.buffer[self.buffer.startIndex..<index]
                self.buffer.removeSubrange(self.buffer.startIndex...index)
                self.handle(String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if !complete { self.read() }
        }
    }
    private func handle(_ line: String) {
        lock.withLock { commands.append(line) }
        let verb = line.split(separator: " ").first.map(String.init)?.uppercased() ?? ""
        let argument = line.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
        let renaming = previousVerb == "RNFR"
        previousVerb = verb
        let delay = replyDelays[verb] ?? 0
        let dropping: Bool = lock.withLock {
            guard let index = dropOnArrival.firstIndex(of: verb) else { return false }
            dropOnArrival.remove(at: index); return true
        }
        if dropping { dropControl(); return }
        switch verb {
        case "USER": send("331 Necesita contraseña\r\n")
        case "PASS": send(argument == "secreta" ? "230 Sesión iniciada\r\n" : "530 Credenciales incorrectas\r\n")
        case "TYPE": send("200 Modo binario\r\n")
        case "PWD": send("257 \"/\"\r\n")
        case "FEAT": send("211-Extensiones\r\n MLSD\r\n EPSV\r\n211 Fin\r\n")
        case "EPSV": openDataListener()
        case "MLSD":
            let listing = listings[argument] ?? ""
            startTransfer { connection in
                connection.send(content: Data(listing.utf8), isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        case "RETR":
            guard let payload = files[argument] else { send("550 No existe\r\n"); return }
            startTransfer { connection in
                if self.stallRetrievals { return }
                connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        case "STOR":
            let path = argument
            startTransfer(automaticCompletion: false) { [weak self] connection in
                var received = Data()
                func pump() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, _ in
                        if let data { received.append(data) }
                        if complete {
                            guard let self else { return }
                            let drop: Bool = self.lock.withLock {
                                self.stored[path] = received
                                defer { self.dropInsteadOfConfirmingUpload = false }
                                return self.dropInsteadOfConfirmingUpload
                            }
                            if drop { self.dropControl() } else { self.send("226 Subida completa\r\n") }
                            connection.cancel()
                        } else { pump() }
                    }
                }
                pump()
            }
            return   // the 226 is sent once the upload finishes
        case "MKD": send("257 \"\(argument)\" creada\r\n")
        case "DELE", "RMD": send("250 Eliminado\r\n")
        case "RNFR": renameSource = argument; send("350 Listo para el nuevo nombre\r\n", after: delay)
        case "RNTO":
            if renaming { lock.withLock { if let moved = stored.removeValue(forKey: renameSource) { stored[argument] = moved } } }
            send(renaming ? "250 Renombrado\r\n" : "503 RNFR primero\r\n")
        case "NOOP": send("200 Sigo aquí\r\n")
        case "QUIT": send("221 Adiós\r\n")
        default: send("502 No implementado\r\n")
        }
    }
    private func openDataListener() {
        dataListener?.cancel()
        // Each passive request gets a fresh channel: reusing the previous one would send data down a closed socket.
        dataConnection?.cancel(); dataConnection = nil; pendingData = nil
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { send("425 Sin canal de datos\r\n"); return }
        dataListener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.dataConnection = connection
            connection.start(queue: self.queue)
            if let action = self.pendingData { self.pendingData = nil; action(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state, let port = listener.port?.rawValue else { return }
            self?.send("229 Modo pasivo extendido (|||\(port)|)\r\n")
        }
        listener.start(queue: queue)
    }
    /// Announces the transfer, then runs `action` as soon as the client opens the data connection.
    private func startTransfer(automaticCompletion: Bool = true, _ action: @escaping (NWConnection) -> Void) {
        send("150 Abriendo el canal de datos\r\n")
        if let connection = dataConnection, dataListener != nil {
            action(connection)
        } else {
            pendingData = action
        }
        // STOR sends its own 226 when EOF arrives; scheduling a second one corrupts the next operation.
        guard automaticCompletion else { return }
        // Downloads and listings finish as soon as the data connection closes.
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.pendingData == nil else { return }
            self.send("226 Transferencia completa\r\n")
        }
    }
}

@MainActor
final class FTPTests: XCTestCase {

    // MARK: - Parsing

    func testPassiveRepliesAreParsedInBothForms() {
        XCTAssertEqual(FTPSession.parseEPSV("229 Entering Extended Passive Mode (|||51234|)"), 51234)
        XCTAssertNil(FTPSession.parseEPSV("229 sin paréntesis"))
        XCTAssertEqual(FTPSession.parsePASV("227 Entering Passive Mode (10,0,0,1,200,21)"), 200 * 256 + 21)
        XCTAssertEqual(FTPSession.parsePASV("227 Passive (127,0,0,1,0,21)"), 21)
        XCTAssertNil(FTPSession.parsePASV("227 Entering Passive Mode (10,0,0,1,300,21)"), "Un octeto fuera de rango no es un puerto")
        XCTAssertNil(FTPSession.parsePASV("227 sin números"))
    }

    func testMLSDListingKeepsTypesSizesAndDatesAndDropsTheDirectoryItself() {
        let text = """
        type=cdir;modify=20260101120000; /fotos
        type=pdir;modify=20260101120000; ..
        type=dir;modify=20260102130000; Viaje de verano
        type=file;size=2048;modify=20260103140500; informe final.pdf
        basura sin formato
        """
        let files = FTPListing.parseMLSD(text, parent: "/fotos")
        XCTAssertEqual(files.map(\.name), ["Viaje de verano", "informe final.pdf"], "cdir y pdir no son contenido")
        XCTAssertTrue(files[0].isFolder)
        XCTAssertNil(files[0].size, "Una carpeta no declara tamaño")
        XCTAssertEqual(files[1].size, 2048)
        XCTAssertEqual(files[1].id, "/fotos/informe final.pdf", "El identificador es la ruta completa")
        XCTAssertEqual(files[1].mime, "application/pdf")
        var components = DateComponents()
        components.year = 2026; components.month = 1; components.day = 3
        components.hour = 14; components.minute = 5; components.second = 0
        components.timeZone = TimeZone(secondsFromGMT: 0)
        XCTAssertEqual(files[1].modified, Calendar(identifier: .gregorian).date(from: components), "modify viene en UTC")
    }

    func testUnixAndDOSListingsAreUnderstood() {
        let unix = """
        total 12
        drwxr-xr-x   2 ana  staff   4096 Jan  1 12:00 Mi carpeta
        -rw-r--r--   1 ana  staff   1234 Jan  1 12:00 nota con espacios.txt
        lrwxrwxrwx   1 ana  staff      7 Jan  1 12:00 enlace -> destino
        """
        let files = FTPListing.parseLIST(unix, parent: "/base")
        XCTAssertEqual(files.map(\.name), ["Mi carpeta", "nota con espacios.txt", "enlace"])
        XCTAssertTrue(files[0].isFolder)
        XCTAssertEqual(files[1].size, 1234)
        XCTAssertFalse(files[2].isFolder, "Un enlace simbólico no se trata como carpeta")
        XCTAssertEqual(files[1].id, "/base/nota con espacios.txt")

        // A Unix listing also names devices, pipes and sockets. They are not content and cannot be transferred, and
        // sending them down the DOS parser invented entries with nonsense names and sizes.
        let exotic = """
        crw-rw-rw-   1 root  wheel    3,   2 Jan  1 12:00 null
        prw-r--r--   1 ana   staff      0 Jan  1 12:00 tuberia
        srwxrwxrwx   1 ana   staff      0 Jan  1 12:00 socket
        -rw-r--r--   1 ana   staff   1234 Jan  1 12:00 de verdad.txt
        """
        XCTAssertEqual(FTPListing.parseLIST(exotic, parent: "/").map(\.name), ["de verdad.txt"])

        let dos = """
        01-01-26  12:00PM       <DIR>          Carpeta
        01-01-26  12:00PM                 1234 archivo.txt
        """
        let windows = FTPListing.parseLIST(dos, parent: "/")
        XCTAssertEqual(windows.map(\.name), ["Carpeta", "archivo.txt"])
        XCTAssertTrue(windows[0].isFolder)
        XCTAssertEqual(windows[1].size, 1234)
        XCTAssertEqual(windows[1].id, "/archivo.txt")
    }

    func testEndpointParsingChoosesSchemePortAndBase() throws {
        let plain = try FTPProvider.ftpEndpoint("ftp://servidor.example.com/carpeta/")
        XCTAssertEqual(plain.host, "servidor.example.com")
        XCTAssertEqual(plain.port, 21)
        XCTAssertEqual(plain.base, "/carpeta")
        if case .none = plain.security {} else { XCTFail("ftp:// no debe cifrarse") }

        let secure = try FTPProvider.ftpEndpoint("ftps://nas.local")
        XCTAssertEqual(secure.port, 990, "FTPS implícito usa el 990 por omisión")
        XCTAssertEqual(secure.base, "/")
        if case .implicitTLS = secure.security {} else { XCTFail("ftps:// debe cifrarse") }

        XCTAssertEqual(try FTPProvider.ftpEndpoint("ftp://nas.local:2121/x").port, 2121)
        XCTAssertThrowsError(try FTPProvider.ftpEndpoint("no es una dirección"))
    }

    func testTheRootHasNoBreadcrumbsOfItsOwn() async throws {
        // "root" is iCloudy's alias, not a folder. Reading it as a path invented a crumb called "root", which is
        // where "Ir a la carpeta" landed for anything uploaded to the top of the account.
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        XCTAssertTrue(try (api.provider as! FTPProvider).ftpTrail(id: "root").isEmpty, "El alias no es una carpeta")
        XCTAssertEqual(try (api.provider as! FTPProvider).ftpTrail(id: "/uno/dos").map(\.name), ["uno", "dos"])
        // WebDAV addresses items the same way and had the same phantom.
        let webdav = CloudAPI(account: Account(id: "webdav:test", cloud: .webdav, name: "Test", email: "ana@test",
                                               clientID: "", clientSecret: nil, serverURL: "https://dav.example.com/dav"))
        XCTAssertTrue((webdav.provider as! WebDAVProvider).webdavTrail(id: "root").isEmpty)
        XCTAssertEqual((webdav.provider as! WebDAVProvider).webdavTrail(id: "/uno/dos").map(\.name), ["uno", "dos"])
    }

    func testTheSessionAsksForUTF8AndExplainsARefusedCertificate() async throws {
        // Older Windows servers answer in the local code page unless told otherwise, which turned accented names
        // into mojibake. Servers that do not know the command answer 500 and carry on.
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        _ = try await api.list(parent: "root")
        XCTAssertTrue(server.log().contains("OPTS UTF8 ON"), server.log().description)

        // A NAS with its own certificate is the usual cause of a TLS refusal, and the bare status said nothing.
        let described = FTPSession.describe(NWError.tls(-9807))
        XCTAssertTrue(described.localizedDescription.contains("certificado"), described.localizedDescription)
        XCTAssertTrue(described.localizedDescription.contains("-9807"), described.localizedDescription)
        // Anything that is not a TLS failure is passed through untouched.
        let plain = FTPSession.describe(NWError.posix(.ECONNREFUSED))
        XCTAssertFalse(plain.localizedDescription.contains("certificado"), plain.localizedDescription)
    }

    func testCapabilitiesHideWhatFTPCannotDo() {
        let ftp = Cloud.ftp.capabilities
        XCTAssertEqual(ftp.signIn, .password)
        XCTAssertTrue(ftp.search, "Sin búsqueda propia: iCloudy recorre el árbol")
        XCTAssertFalse(ftp.publicLinks)
        XCTAssertFalse(ftp.copy, "FTP no copia en el servidor")
        XCTAssertFalse(ftp.quota)
        XCTAssertFalse(ftp.reversibleTrash, "DELE es definitivo")
        XCTAssertEqual(ftp.sessionLimit, 1, "Una sola conexión de control")
        XCTAssertTrue(Cloud.ftp.isSelfHosted)
        XCTAssertTrue(Cloud.webdav.isSelfHosted)
        XCTAssertFalse(Cloud.google.isSelfHosted)
    }

    // MARK: - Real socket round trip

    private func account(port: UInt16) -> Account {
        Account(id: "ftp:test", cloud: .ftp, name: "Test", email: "ana@test", clientID: "", clientSecret: nil,
                serverURL: "ftp://127.0.0.1:\(port)/")
    }
    private func client(port: UInt16) -> CloudAPI {
        CloudAPI(account: account(port: port), tokenProvider: { Data("ana:secreta".utf8).base64EncodedString() })
    }
    /// Keeps a broken expectation from stalling the suite for the full production timeout.
    private func hurry(_ api: CloudAPI) async throws { await (try await (api.provider as! FTPProvider).ftp()).setTimeout(6) }

    func testListsDownloadsAndUploadsAgainstARealServer() async throws {
        let payload = Data(repeating: 65, count: 5000)
        let listing = "type=dir;modify=20260101120000; Documentos\r\ntype=file;size=5000;modify=20260101120000; datos.bin\r\n"
        let server = try FakeFTPServer(files: ["/datos.bin": payload], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)

        let files = try await api.list(parent: "root")
        XCTAssertEqual(files.map(\.name), ["Documentos", "datos.bin"], "Carpetas primero")
        XCTAssertEqual(files[1].size, 5000)
        XCTAssertTrue(server.log().contains("USER ana"), "Se autentica antes de listar")
        XCTAssertTrue(server.log().contains("TYPE I"), "Las transferencias son binarias")
        XCTAssertTrue(server.log().contains("MLSD /"), "Se prefiere MLSD cuando FEAT lo anuncia")

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        try await api.download(file: files[1], to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), payload, "El archivo llega entero")

        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("contenido subido".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var checkpoint = UploadCheckpoint(total: 16, modified: try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let receipt = try await api.resumableUpload(local: source, parent: "root", name: "subido.txt", replacing: nil,
                                                    checkpoint: checkpoint, save: { checkpoint = $0 }, progress: { _, _ in })
        XCTAssertEqual(receipt.remoteID, "/subido.txt")
        XCTAssertEqual(receipt.verification, .unavailable, "FTP no informa de ninguna suma de verificación")
        XCTAssertEqual(server.uploaded()["/subido.txt"], Data("contenido subido".utf8), "Órdenes recibidas: \(server.log())")
        XCTAssertTrue(checkpoint.complete)
    }

    func testADroppedControlConnectionIsReopenedOnTheNextOperation() async throws {
        // FTP servers close an idle control connection after a few minutes. Before, the next command went down the
        // dead socket and every listing of that account failed until it was disconnected and connected again.
        let listing = "type=file;size=3;modify=20260101120000; a.txt\r\n"
        let server = try FakeFTPServer(files: [:], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let before = try await api.list(parent: "root")
        XCTAssertEqual(before.map(\.name), ["a.txt"])
        await server.dropControlAndWait()
        let after = try await api.list(parent: "root")
        XCTAssertEqual(after.map(\.name), ["a.txt"], "Se vuelve a conectar sola")
        XCTAssertEqual(server.log().filter { $0 == "USER ana" }.count, 2, "Hubo una segunda sesión: \(server.log())")
    }

    func testOperationsOnTheSameSessionRunOneAtATime() async throws {
        // The explorer and the queue share one control connection. Two operations interleaved on it read each
        // other's replies; here a listing, an upload and another listing are started at once and must all succeed.
        let listing = "type=file;size=3;modify=20260101120000; a.txt\r\n"
        let server = try FakeFTPServer(files: [:], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("contenido".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let stamp = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        async let first = api.list(parent: "root")
        async let upload = api.resumableUpload(local: source, parent: "root", name: "s.txt", replacing: nil,
                                               checkpoint: UploadCheckpoint(total: 9, modified: stamp), save: { _ in }, progress: { _, _ in })
        async let second = api.list(parent: "root")
        let (a, receipt, b) = try await (first, upload, second)
        XCTAssertEqual(a.map(\.name), ["a.txt"])
        XCTAssertEqual(b.map(\.name), ["a.txt"])
        XCTAssertEqual(receipt.remoteID, "/s.txt")
        XCTAssertEqual(server.uploaded()["/s.txt"], Data("contenido".utf8), "Órdenes: \(server.log())")
        // Every data transfer opens its own passive channel, and they must not overlap: a STOR between two MLSDs.
        let transfers = server.log().filter { $0.hasPrefix("MLSD") || $0.hasPrefix("STOR") }
        XCTAssertEqual(transfers.count, 3, "\(server.log())")
    }

    func testRenamingOntoATakenNameIsRefusedBeforeTheServerOverwritesIt() async throws {
        // RNTO replaces an existing file without a word on most servers, and FTP has no bin. This is also what undoing
        // a rename comes through.
        let listing = "type=file;size=3;modify=20260101120000; a.txt\r\ntype=file;size=9;modify=20260101120000; b.txt\r\n"
        let server = try FakeFTPServer(files: [:], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let file = CloudFile(id: "/a.txt", name: "a.txt", mime: "text/plain", size: 3, modified: nil, webURL: nil, isFolder: false)
        do { try await api.rename(file: file, name: "b.txt"); XCTFail("Must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Ya existe"), error.localizedDescription) }
        XCTAssertFalse(server.log().contains { $0.hasPrefix("RNFR") || $0.hasPrefix("RNTO") }, "\(server.log())")
        try await api.rename(file: file, name: "c.txt")
        XCTAssertEqual(Array(server.log().suffix(2)), ["RNFR /a.txt", "RNTO /c.txt"])
    }

    func testPlainFTPToAServerOutsideTheLocalNetworkNeedsAnExplicitYes() async throws {
        // Refused before any connection: no password is sent to find out.
        do { _ = try await FTPAuthentication().signInFTP(server: "ftp://ftp.ejemplo.com", username: "ana", password: "secreta"); XCTFail("Must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("sin cifrar"), error.localizedDescription) }
        do { _ = try await FTPAuthentication().signInFTP(server: "ftp.ejemplo.com", username: "ana", password: "secreta"); XCTFail("Must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains("sin cifrar"), error.localizedDescription) }
    }

    func testRenameIsOneExchangeThatNothingCanInterrupt() async throws {
        // The server forgets RNFR as soon as another command arrives. RNFR and RNTO used to be two operations on the
        // shared session, so a command started while RNFR was waiting for its reply ran between them and the RNTO was
        // refused. The fake server answers RNFR slowly and refuses an RNTO that does not follow it, as vsftpd does.
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        server.replyDelays["RNFR"] = 0.4
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let session = try await (api.provider as! FTPProvider).ftp()
        _ = try await session.command("PWD")   // connected, so the rename starts with RNFR straight away

        let file = CloudFile(id: "/a.txt", name: "a.txt", mime: "text/plain", size: 3, modified: nil, webURL: nil, isFolder: false)
        async let renamed: Void = api.rename(file: file, name: "b.txt")
        try await wait(until: { server.log().last == "RNFR /a.txt" }, "La otra orden tiene que llegar mientras RNFR espera: \(server.log())")
        let interloper = try await session.command("PWD")
        try await renamed
        XCTAssertEqual(interloper.code, 257)
        XCTAssertEqual(Array(server.log().suffix(3)), ["RNFR /a.txt", "RNTO /b.txt", "PWD"], "\(server.log())")
    }

    func testAChangeWhoseReplyIsLostIsReportedAsUncertainAndNotRepeated() async throws {
        // The connection drops right after a command that changes the server. It may or may not have been carried
        // out, so repeating it is wrong either way: a second DELE or RNTO fails on the result of the first, and a
        // second MKD does it twice. Before, all of them were sent again on a new connection.
        let listing = "type=file;size=3;modify=20260101120000; a.txt\r\n"
        let server = try FakeFTPServer(files: [:], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        _ = try await api.list(parent: "root")
        let file = CloudFile(id: "/a.txt", name: "a.txt", mime: "text/plain", size: 3, modified: nil, webURL: nil, isFolder: false)
        let operations: [(verb: String, run: () async throws -> Void)] = [
            ("DELE", { try await api.trash(file: file) }),
            ("MKD", { _ = try await api.createFolder(name: "Nueva", parent: "root") }),
            ("RNTO", { try await api.rename(file: file, name: "b.txt") }),
            ("RMD", { try await api.trash(file: CloudFile(id: "/vacía", name: "vacía", mime: "application/vnd.google-apps.folder",
                                                          size: nil, modified: nil, webURL: nil, isFolder: true)) })
        ]
        for operation in operations {
            server.drop(on: operation.verb)
            do {
                try await operation.run()
                XCTFail("\(operation.verb): sin respuesta no puede darse por hecho")
            } catch {
                XCTAssertTrue(error is FTPSession.OutcomeUncertain, "\(operation.verb): \(error)")
                XCTAssertTrue(error.localizedDescription.contains("no se sabe si llegó a aplicarse"), error.localizedDescription)
            }
            XCTAssertEqual(server.count(operation.verb), 1, "\(operation.verb) no se repite: \(server.log())")
            // The session is not left reading a reply that may still come; the next operation connects again.
            let after = try await api.list(parent: "root")
            XCTAssertEqual(after.map(\.name), ["a.txt"])
        }
        XCTAssertEqual(server.count("RNFR"), 1, "Tampoco se repite el par entero: \(server.log())")
    }

    func testAReadWhoseReplyIsLostIsRepeatedOnANewConnection() async throws {
        // Reading twice changes nothing, so a listing, or the RNFR half of a rename, is simply sent again.
        let listing = "type=file;size=3;modify=20260101120000; a.txt\r\n"
        let server = try FakeFTPServer(files: [:], listings: ["/": listing])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        _ = try await api.list(parent: "root")
        server.drop(on: "MLSD")
        let listed = try await api.list(parent: "root")
        XCTAssertEqual(listed.map(\.name), ["a.txt"])
        XCTAssertEqual(server.count("MLSD"), 3, "\(server.log())")

        server.drop(on: "RNFR")
        let file = CloudFile(id: "/a.txt", name: "a.txt", mime: "text/plain", size: 3, modified: nil, webURL: nil, isFolder: false)
        try await api.rename(file: file, name: "b.txt")
        XCTAssertEqual(server.count("RNFR"), 2, "RNFR solo nombra; repetirlo no cambia nada: \(server.log())")
        XCTAssertEqual(server.count("RNTO"), 1)
        XCTAssertEqual(Array(server.log().suffix(2)), ["RNFR /a.txt", "RNTO /b.txt"])
    }

    func testAnUploadWhoseConfirmationIsLostIsReportedAsUncertain() async throws {
        // Every byte reached the server, then the connection dropped instead of the 226. The file may be complete;
        // uploading it again on our own would hide that, and failing as if nothing happened would be wrong too.
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("contenido".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var checkpoint = UploadCheckpoint(total: 9, modified: try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        server.dropInsteadOfConfirmingNextUpload()
        do {
            _ = try await api.resumableUpload(local: source, parent: "root", name: "s.txt", replacing: nil,
                                              checkpoint: checkpoint, save: { checkpoint = $0 }, progress: { _, _ in })
            XCTFail("Sin confirmación no hay subida terminada")
        } catch {
            XCTAssertTrue(error is FTPSession.OutcomeUncertain, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("no se sabe si el archivo quedó guardado"), error.localizedDescription)
        }
        XCTAssertEqual(server.count("STOR"), 1, "La subida no se repite sola: \(server.log())")
        XCTAssertFalse(checkpoint.complete)
        // Under the hidden name: the real one is never touched by an upload that did not finish for sure.
        XCTAssertEqual(server.uploaded()["/.s.txt.icloudy-part"], Data("contenido".utf8), "El servidor sí la tenía")
        XCTAssertNil(server.uploaded()["/s.txt"])
    }

    func testAQuietConnectionIsCheckedBeforeAChangeIsSentDownIt() async throws {
        // A server that dropped an idle connection is only noticed when something is sent. For a change that would be
        // too late to repeat it, so a quiet connection is tested with NOOP first and reopened there.
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let session = try await (api.provider as! FTPProvider).ftp()
        await session.setIdleProbe(0)
        _ = try await api.list(parent: "root")
        await server.dropControlAndWait()
        let path = try await api.createFolder(name: "Nueva", parent: "root")
        XCTAssertEqual(path, "/Nueva")
        XCTAssertEqual(server.count("MKD"), 1, "\(server.log())")
        XCTAssertEqual(server.count("USER"), 2, "Se volvió a conectar antes de enviar el cambio: \(server.log())")
        XCTAssertEqual(server.count("NOOP"), 0, "El NOOP murió con la conexión vieja; la nueva no lo necesita: \(server.log())")
        // On a connection in use there is no extra round trip.
        await session.setIdleProbe(60)
        _ = try await api.createFolder(name: "Otra", parent: "root")
        XCTAssertEqual(server.count("NOOP"), 0)
        await session.setIdleProbe(0)
        _ = try await api.createFolder(name: "Tercera", parent: "root")
        XCTAssertEqual(server.count("NOOP"), 1, "\(server.log())")
    }

    func testALineBreakInANameNeverReachesTheServer() async throws {
        // A command ends at CR LF, so "informe\rDELE /index.html" would be two commands. It is refused before the
        // socket, and the name rules refuse it before the transfer even starts.
        XCTAssertNotNil(FileNames.problem(with: "informe\rDELE /index.html", for: .ftp))
        XCTAssertNotNil(FileNames.problem(with: "dos\nlíneas.txt", for: .ftp))
        XCTAssertNotNil(FileNames.problem(with: "a\r\nb", for: .ftp), "CR LF is one Swift character; it must still be caught")
        XCTAssertNil(FileNames.problem(with: "informe final.pdf", for: .ftp))
        XCTAssertFalse(FTPSession.isSafeLine("STOR a\r\nDELE b"))
        XCTAssertTrue(FTPSession.isSafeLine("STOR a b"))
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = client(port: port)
        try await hurry(api)
        let session = try await (api.provider as! FTPProvider).ftp()
        do { _ = try await session.command("STOR a\r\nDELE /b"); XCTFail("Debe rechazarse") }
        catch { XCTAssertTrue(error.localizedDescription.contains("salto de línea"), error.localizedDescription) }
        XCTAssertFalse(server.log().contains { $0.hasPrefix("DELE") }, server.log().description)
    }

    func testCredentialsTypedIntoTheAddressAreStrippedFromWhatIsStored() async throws {
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let oauth = FTPAuthentication()
        let (account, credential) = try await oauth.signInFTP(server: "ftp://ana:secreta@127.0.0.1:\(port)/", username: "", password: "")
        XCTAssertEqual(account.serverURL, "ftp://127.0.0.1:\(port)/", "La contraseña no acaba en accounts.json")
        XCTAssertFalse(account.id.contains("secreta"))
        XCTAssertEqual(credential.accessToken, Data("ana:secreta".utf8).base64EncodedString(), "Pero sí se usa para entrar")
        XCTAssertTrue(server.log().contains("PASS secreta"))
    }

    func testWrongPasswordIsReportedWithoutStoringAnything() async throws {
        let server = try FakeFTPServer(files: [:], listings: ["/": ""])
        let port = try await server.start()
        defer { server.stop() }
        let api = CloudAPI(account: account(port: port), tokenProvider: { Data("ana:mala".utf8).base64EncodedString() })
        do {
            _ = try await api.list(parent: "root")
            XCTFail("Una contraseña incorrecta debe fallar")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("usuario o la contraseña"), error.localizedDescription)
        }
    }
}
