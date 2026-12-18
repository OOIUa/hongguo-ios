// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

/// An opt-in always belongs to a verified profile. Never carry it across an account switch.
struct ProgressUploadPreference {
    let defaults: UserDefaults
    private let legacy = "account.progressUploadsEnabled"

    private func key(_ owner: String) -> String {
        let digest = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        return "account.progressUploadsEnabled." + digest
    }

    func restore(savedOwner: String?) -> Bool {
        defer { defaults.removeObject(forKey: legacy) }
        guard let owner = savedOwner, !owner.isEmpty else { return false }
        if defaults.object(forKey: key(owner)) == nil, let old = defaults.object(forKey: legacy) as? Bool {
            set(old, for: owner)
        }
        return enabled(for: owner)
    }

    func enabled(for owner: String) -> Bool {
        !owner.isEmpty && defaults.bool(forKey: key(owner))
    }

    func set(_ enabled: Bool, for owner: String) {
        guard !owner.isEmpty else { return }
        defaults.set(enabled, forKey: key(owner))
    }
}

enum AccountRecovery {
    static func canRetryAfterReconnect(_ error: Error) -> Bool {
        guard let network = error as? URLError else { return false }
        switch network.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .timedOut, .dataNotAllowed, .internationalRoamingOff: return true
        default: return false
        }
    }
}
