// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Keep both original records for cancellation even when they share one tile.
struct ReservationListing: Identifiable {
    let local: DeviceReservation?
    let cloud: CloudReservation?
    let item: CloudReservation
    var id: String { local.map { "device:\($0.id)" } ?? "cloud:\(item.id)" }

    /// Cached cloud rows may already be in memory before the account is verified.
    static func playable(_ entries: [DeviceReservation], cloud: [CloudReservation], owner: String?) -> [Drama] {
        let visible = owner?.isEmpty == false ? cloud : []
        return merge(entries, cloud: visible).compactMap { $0.item.canOpen ? $0.item.drama : nil }
    }

    static func merge(_ entries: [DeviceReservation], cloud: [CloudReservation]) -> [Self] {
        var remaining = cloud
        var rows = [Self]()
        for local in entries {
            let match = remaining.firstIndex { saved in local.identifiers.contains(where: saved.matches) }
            let account = match.map { remaining.remove(at: $0) }
            let localItem = CloudReservation(drama: local.drama, online: local.online, publishText: local.publishText,
                                             publishAt: local.publishAt, itemID: local.id)
            let chosen: CloudReservation
            if let account, !local.online && (account.online || local.publishAt == 0 && (account.publishAt ?? 0) > 0) {
                chosen = account
            } else {
                chosen = localItem
            }
            rows.append(Self(local: local, cloud: account, item: chosen))
        }
        return rows + remaining.map { Self(local: nil, cloud: $0, item: $0) }
    }
}

struct ReservationDisk {
    let url: URL

    func read() throws -> [DeviceReservation] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        let rows = try JSONDecoder().decode([DeviceReservation].self, from: data)
        guard rows.allSatisfy({ row in row.identifiers.allSatisfy { ProtocolJSON.identifier($0) != nil } }),
              Set(rows.map(\.id)).count == rows.count else {
            throw HGError.message("预约数据有误")
        }
        return DeviceReservation.coalesced(rows)
    }

    func write(_ entries: [DeviceReservation]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}
