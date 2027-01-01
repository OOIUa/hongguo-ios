// SPDX-License-Identifier: GPL-3.0-only
#if DEBUG
import Foundation
import UIKit

/// Opt-in simulator check. Use the production loaders without restoring an account or opening a player.
@MainActor
enum TVLiveCheck {
    private static var runID: String? {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-TVLiveCheck"),
              let id = process.environment["HONGGUO_LIVE_ID"], UUID(uuidString: id) != nil else { return nil }
        return id
    }

    static var isRequested: Bool { runID != nil }

    // Only fixed status strings, numeric error codes and counts cross the simulator boundary.
    // Write atomically after each stage so a timeout also identifies the request in progress.
    private struct Report: Encodable {
        let runID: String
        var stage = "search"
        var search = "skipped"
        var searchCount = 0
        var searchCoverCount = 0
        var rank = "skipped"
        var selectedBy = "none"
        var cover = "skipped"
        var detail = "skipped"
        var episodeCount = 0
        var announcedCount = 0
        var source = "none"
        var primaryIssue = "none"

        func write() throws {
            let folder = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("tv-live.json"), options: .atomic)
        }
    }

    private static func code(_ error: Error) -> String {
        // Search can also return the shared iOS service error, without a typed transport code.
        if let shared = error as? HGError, case .message(let text) = shared {
            if text.contains("空响应") { return "emptyBody" }
            if let match = text.range(of: #"HTTP [1-5][0-9]{2}"#, options: .regularExpression) {
                return "http" + String(text[match].suffix(3))
            }
        }
        return TVDiagnostics.code(error)
    }

    static func runIfRequested() async -> Bool {
        guard let runID else { return false }
        var report = Report(runID: runID)
        do {
            try report.write()
            var selection: Drama?
            do {
                let page = try await DramaAPI.shared.search(query: "重生", offset: 0)
                report.searchCount = page.dramas.count
                report.searchCoverCount = page.dramas.filter { TVArtwork.url($0.coverURL) != nil }.count
                selection = page.dramas.first
                report.search = selection == nil ? "noResults" : "ok"
            } catch { report.search = code(error) }

            if selection == nil && !Task.isCancelled {
                report.stage = "rank"
                try report.write()
                do {
                    let page = try await DramaAPI.shared.rank(board: .all, page: 1)
                    selection = page.entries.first?.drama
                    report.rank = selection == nil ? "noResults" : "ok"
                } catch { report.rank = code(error) }
            }

            if let card = selection, !Task.isCancelled {
                report.selectedBy = report.search == "ok" ? "search" : "rank"
                report.stage = "cover"
                try report.write()
                do {
                    let image = try await TVCoverLoader.shared.image(for: card)
                    report.cover = image.size.width > 0 && image.size.height > 0 ? "ok" : "invalidImage"
                } catch { report.cover = code(error) }

                if !Task.isCancelled {
                    report.stage = "detail"
                    try report.write()
                    do {
                        let show = try await TVShowLoader.load(card)
                        if show.drama.id != card.id {
                            report.detail = "mismatch"
                        } else {
                            report.episodeCount = show.episodes.count
                            report.announcedCount = show.drama.episodeCount
                            report.detail = show.episodes.isEmpty ? "noEpisodes" : "ok"
                            report.primaryIssue = show.primaryIssue ?? "none"
                            report.source = show.isPublicListing ? "public" : "catalogue"
                        }
                    } catch { report.detail = code(error) }
                }
            }
            report.stage = Task.isCancelled ? "cancelled" : "done"
            try report.write()
        } catch {
            print("[TVLiveCheck] reportWriteFailed")
        }
        return true
    }
}
#endif
