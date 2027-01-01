// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum TVShowLoader {
    static func load(_ card: Drama, allowPublic: Bool = true, forceRefresh: Bool = false) async throws -> Show {
        if card.id == TestReel.id { return Show(detail: TestReel.detail) }
        let fallback: () async throws -> DramaDetail = {
            let html = try await TVPublicCatalog.page(id: card.id, player: true)
            return try TVPublicCatalog.parseListing(html, for: card)
        }
        return try await TVShowRecovery.resolve(full: {
            try await DramaAPI.shared.detail(drama: card, retryEmpty: false, forceRefresh: forceRefresh)
        }, publicListing: allowPublic ? fallback : nil, refreshing: forceRefresh)
    }
}
