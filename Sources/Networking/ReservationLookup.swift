// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreFoundation

/// A reservation can acquire a different playable series id. Never match by title.
struct DeviceReservation: Codable, Identifiable, Sendable {
    let id: String
    let token: UUID
    var drama: Drama
    var publishText: String
    var publishAt: Int64 = 0
    var online = false
    var checkedAt: Date?
    var checkFailed = false
    var aliases: Set<String> = []

    var identifiers: Set<String> { aliases.union([id, drama.id]) }

    init(drama: Drama, text: String) {
        self.id = drama.id
        self.drama = drama
        self.token = UUID()
        self.publishText = text
    }

    func needsCheck(at now: Date) -> Bool {
        guard !online else { return false }
        guard let checkedAt, checkedAt <= now else { return true }
        let deadline = Date(timeIntervalSince1970: Double(publishAt) / 1000)
        if checkedAt < deadline && deadline <= now { return true }
        return now.timeIntervalSince(checkedAt) >= (checkFailed ? 300 : 14_400)
    }

    private static func identifier(_ value: Any?) -> String? {
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        return ProtocolJSON.identifier(value)
    }

    /// Reservation cards are the authority for mappings. Conflicting ids must not trigger a reminder.
    mutating func applySchedule(_ response: [String: Any]) -> Bool {
        func value(_ row: [String: Any], _ key: String) -> String? {
            Self.identifier(row[key + "_str"]) ?? Self.identifier(row[key])
        }
        var mapped = Set<String>()
        var foundDate = false
        for tab in ProtocolJSON.array(response["search_tabs"]) {
            for cell in ProtocolJSON.array(ProtocolJSON.dictionary(tab)["data"]) {
                for card in ProtocolJSON.array(ProtocolJSON.dictionary(cell)["subscribe_items"]) {
                    let row = ProtocolJSON.dictionary(card)
                    guard value(row, "item_id") == id else { continue }
                    for source in [row, ProtocolJSON.dictionary(row["subscribe_data"]), ProtocolJSON.dictionary(row["video_data"])] {
                        if let linked = value(source, "series_id") { mapped.insert(linked) }
                    }
                    guard !foundDate else { continue }
                    let raw = ProtocolJSON.int64(row["schedule_publish_time"])
                    let stamp = raw > 0 && raw < 10_000_000_000 ? raw * 1_000 : raw
                    let label = String(ProtocolJSON.text(row["sub_info"]).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
                    if stamp > 0 && stamp != publishAt { publishAt = stamp; publishText = "" }
                    if !label.isEmpty { publishText = label }
                    foundDate = stamp > 0 || !label.isEmpty
                }
            }
        }
        guard mapped.count < 2 else { return false }
        if let linked = mapped.first, linked != drama.id {
            drama = Drama(id: linked, title: drama.title, coverURL: drama.coverURL, summary: drama.summary, episodeCount: 0)
        }
        return true
    }

    /// Look at unmodified catalogue rows. The regular detail parser also numbers trailers.
    mutating func applyCatalogue(_ data: [String: Any]) {
        let video = ProtocolJSON.dictionary(ProtocolJSON.dictionary(data[drama.id])["video_data"])
        if let series = Self.identifier(video["series_id_str"]) ?? Self.identifier(video["series_id"]), series != drama.id { return }
        // The creator catalogue here may contain a single preview. It cannot prove a release.
        guard ProtocolJSON.integer(video["content_type"]) != 1003 else { return }
        var first: (index: Int, id: String)?
        var count = 0
        for value in ProtocolJSON.array(video["video_list"]) {
            let row = ProtocolJSON.dictionary(value)
            let index = Self.identifier(row["vid_index"]).flatMap(Int.init) ?? 0
            let label = ProtocolJSON.text(row["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard index > 0, let vid = Self.identifier(row["vid"]),
                  !["预告", "预告片"].contains(label) else { continue }
            count = max(count, index)
            if index < (first?.index ?? Int.max) { first = (index, vid) }
        }
        guard let first else { return }
        drama = Drama(id: drama.id, title: drama.title, coverURL: drama.coverURL, summary: drama.summary,
                      episodeCount: count, firstEpisodeVID: first.id)
        online = true
    }

    static func coalesced(_ entries: [Self]) -> [Self] {
        var rows: [Self] = []
        var positions: [String:Int] = [:]
        for entry in entries {
            guard let index = positions[entry.drama.id] else {
                positions[entry.drama.id] = rows.count
                rows.append(entry)
                continue
            }
            let previous = rows[index]
            var best = previous.online || !entry.online ? previous : entry
            best.aliases = previous.identifiers.union(entry.identifiers).subtracting([best.id, best.drama.id])
            rows[index] = best
        }
        return rows
    }
}
