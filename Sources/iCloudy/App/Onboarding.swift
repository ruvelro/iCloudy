import Foundation

/// When the window shows the welcome instead of the explorer, and when it offers the next steps after the first
/// account. The welcome is for a Mac with no account: the first launch, and any time the last one is disconnected.
@MainActor
@Observable
final class Onboarding {
    static let launchedKey = "welcome.launchedBefore"
    static let nextStepsKey = "welcome.nextStepsDismissed"

    /// False until the accounts have been read once on this Mac. On the very first launch there is nothing in the
    /// Keychain to wait for, so the welcome shows at once instead of «Abriendo el Llavero…».
    private(set) var launchedBefore: Bool
    /// True from the moment the first account arrives on a Mac that had none, until the person closes the suggestions.
    private(set) var offersNextSteps = false
    /// How many accounts there were the last time the list was known, nil before the first reading.
    @ObservationIgnored private var lastCount: Int?

    init() { launchedBefore = Prefs.bool(Self.launchedKey, default: false) }

    func showsWelcome(accounts: Int, loading: Bool) -> Bool {
        loading ? !launchedBefore : accounts == 0
    }

    /// Called whenever the list of accounts may have changed, and once the stored ones have been read.
    func accountsChanged(count: Int, loading: Bool) {
        guard !loading else { return }
        if !launchedBefore {
            launchedBefore = true
            Prefs.defaults.set(true, forKey: Self.launchedKey)
        }
        defer { lastCount = count }
        guard count > 0 else { offersNextSteps = false; return }
        if lastCount == 0, !Prefs.bool(Self.nextStepsKey, default: false) { offersNextSteps = true }
    }

    func dismissNextSteps() {
        offersNextSteps = false
        Prefs.defaults.set(true, forKey: Self.nextStepsKey)
    }
}

/// Something more the welcome can offer besides connecting a cloud: the ways in that bring accounts from elsewhere,
/// shown under the clouds. Each opens the same sheet as its item in the File menu.
struct WelcomeAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let action: @MainActor (AppModel) -> Void
}

@MainActor
enum WelcomeHooks {
    static var actions: [WelcomeAction] = [
        WelcomeAction(id: "rclone", title: L("Importar remotos de rclone…"), symbol: "square.and.arrow.down.on.square",
                      action: { $0.ui.configTransfer = .rclone }),
        WelcomeAction(id: "configuration", title: L("Importar una configuración…"), symbol: "doc.badge.gearshape",
                      action: { $0.ui.configTransfer = .importArchive }),
    ]
}
