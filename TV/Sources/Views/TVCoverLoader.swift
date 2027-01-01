// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import ImageIO
import UIKit
import SwiftUI

private struct CoverLookupKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var allowCoverLookup: Bool {
        get { self[CoverLookupKey.self] }
        set { self[CoverLookupKey.self] = newValue }
    }
}

/// Visible cards and the blurred backdrop share downloads. Retain only decoded thumbnails in memory.
actor TVCoverLoader {
    static let shared = TVCoverLoader()
    private let cache = NSCache<NSString, UIImage>()
    private var loading: [String: Task<UIImage, Error>] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let limit = 4

    init() {
        cache.totalCostLimit = 40 * 1024 * 1024
        cache.countLimit = 50
    }

    func image(for card: Drama, allowLookup: Bool = true) async throws -> UIImage {
        try Task.checkCancellation()
        let key = card.id + "|" + card.coverURL
        let job = key + (allowLookup ? "|lookup" : "|direct")
        // A single HTTP/2 connection can carry many parallel streams. Bound work across hosts,
        // including the public-page repairs. Scrolled-away cards leave the queue without a request.
        defer {
            if loading.count < limit && !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        while true {
            try Task.checkCancellation()
            if let image = cache.object(forKey: key as NSString) { return image }
            if let task = loading[job] { return try await task.value }
            if loading.count < limit { break }
            await withCheckedContinuation { waiting.append($0) }
        }
        let task = Task {
            try await TVArtwork.load(card: card, allowLookup: allowLookup, download: { url in
                let data = try await TVArtwork.bytes(url)
                return try Self.decode(data)
            }, lookup: { id in
                let html = try await TVPublicCatalog.page(id: id, player: false)
                return TVPublicCatalog.detailCover(html, id: id)
            })
        }
        loading[job] = task
        defer { loading[job] = nil }
        let image = try await task.value
        if let cg = image.cgImage {
            cache.setObject(image, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }

    private static func decode(_ data: Data) throws -> UIImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 800,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw TVNetworkIssue.invalidImage
        }
        return UIImage(cgImage: cg)
    }
}
