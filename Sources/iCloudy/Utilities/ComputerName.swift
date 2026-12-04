import Foundation
import SystemConfiguration

/// The name the person gave this Mac in Sharing settings, for names like a conflict copy's. `Host.current()` can
/// resolve the network names of the machine and wait on DNS; the configuration store answers locally. Read once, on
/// first use, and from `blockingIO`: the first read is still a round trip to configd.
enum ComputerName {
    static let current: String = {
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
        return name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
    }()
}
