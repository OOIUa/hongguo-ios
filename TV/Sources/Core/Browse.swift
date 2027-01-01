// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum Browse {
    static func unique(_ list: [Drama]) -> [Drama] {
        var positions = [String: Int]()
        var results = [Drama]()
        for item in list {
            if let index = positions[item.id] {
                let first = results[index]
                if TVArtwork.url(first.coverURL) == nil, TVArtwork.url(item.coverURL) != nil {
                    results[index] = AccountRules.mergingMetadata(item, update: first)
                }
                results[index].episodeCount = max(first.episodeCount, item.episodeCount)
            } else {
                positions[item.id] = results.count
                results.append(item)
            }
        }
        return results
    }

    static func local(_ query: String, in cards: [Drama]) -> [Drama] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return [] }
        return unique(cards).filter { card in
            card.title.localizedCaseInsensitiveContains(value) ||
            card.summary.localizedCaseInsensitiveContains(value) || card.id == value
        }
    }

    /// Accept a public series number or a normal website link. No arbitrary URL is fetched.
    static func seriesID(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        func valid(_ candidate: String?) -> String? {
            guard let id = ProtocolJSON.identifier(candidate), (15...22).contains(id.count) else { return nil }
            return id
        }
        if let id = valid(text) { return id }
        guard let address = URLComponents(string: text), address.scheme == "https",
              address.host == "hongguoduanju.com", address.user == nil, address.password == nil,
              address.port == nil else { return nil }
        let parts = address.path.split(separator: "/")
        if parts.first == "player", parts.count == 2 || parts.count == 3 { return valid(String(parts[1])) }
        if address.path == "/detail" {
            return valid(address.queryItems?.first { $0.name == "series_id" }?.value)
        }
        return nil
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? max(0, min(3_600_000, seconds)) : 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
