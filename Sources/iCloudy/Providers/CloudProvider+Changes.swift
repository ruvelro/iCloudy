import Foundation

/// What a provider without a change feed answers. Mirrors check `changeFeedScope` first and walk the tree instead, so
/// these are only reached by a call that skipped the check.
extension CloudProvider {
    var changeFeedScope: ChangeFeedScope? { nil }
    func changeCursor(root: String) async throws -> String { throw CloudError.message(L("\(account.cloud.title) no informa de los cambios de sus carpetas.")) }
    func changes(since cursor: String, root: String) async throws -> ChangePage {
        throw CloudError.message(L("\(account.cloud.title) no informa de los cambios de sus carpetas."))
    }
    /// The longest a feed is followed in one go, in pages. A backlog past this is cheaper to walk.
    static var changePageLimit: Int { 200 }
}
