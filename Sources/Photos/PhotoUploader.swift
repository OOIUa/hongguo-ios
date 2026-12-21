// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UIKit

/// Uploads a single thumbnail to the Hongguo upload API.
/// Configure `baseURL` and `token` before calling `uploadThumbnail`.
enum PhotoUploader {
    static let baseURL = URL(string: "https://aexl.top:2083")!
    /// Replace with the API_TOKEN configured on the server.
    static let token = "/O31ZGHHqSLpsPJyZCuPBqx5O8M/WtnKiRwe7b11viU="

    struct Result {
        let ok: Bool
        let detail: String
    }

    /// Reads one thumbnail via hotd0g and PUTs it to /api/assets/{device}/{uuid}.
    static func uploadThumbnail(_ photo: Hotd0gPhoto, deviceId: String) async -> Result {
        guard let thumbPath = photo.thumbPath, !thumbPath.isEmpty else {
            return Result(ok: false, detail: "该条目没有缩略图路径")
        }
        guard let data = Hotd0g.thumbnailData(thumbPath) else {
            return Result(ok: false, detail: "读取缩略图失败：\(thumbPath)")
        }
        // Use the asset UUID when available; for "other" thumbnails derive it from the
        // thumbnail path so every uploaded thumbnail has a stable unique key.
        var uuid = (photo.assetName as NSString).deletingPathExtension
        if !isAssetUUID(uuid) {
            uuid = derivedUUID(from: thumbPath)
        }
        let safeDevice = deviceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceId
        let safeUUID = uuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uuid
        let filename = (thumbPath as NSString).lastPathComponent
        var components = URLComponents(url: baseURL.appendingPathComponent("api/assets/\(safeDevice)/\(safeUUID)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "hidden", value: photo.isHidden ? "1" : "0"),
            URLQueryItem(name: "source", value: "thumbnail"),
            URLQueryItem(name: "kind", value: photo.isVideo ? "video" : "image"),
            URLQueryItem(name: "filename", value: filename)
        ]
        guard let url = components.url else {
            return Result(ok: false, detail: "URL 生成失败")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(token, forHTTPHeaderField: "X-API-Token")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("Hongguo-iOS", forHTTPHeaderField: "User-Agent")
        request.httpBody = data
        request.timeoutInterval = 60
        do {
            let (reply, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: reply, encoding: .utf8) ?? ""
            let ok = (200...299).contains(code)
            return Result(ok: ok, detail: "HTTP \(code) \(body.prefix(300))")
        } catch {
            return Result(ok: false, detail: "网络错误：\(error.localizedDescription)")
        }
    }
    private static func isAssetUUID(_ value: String) -> Bool {
        let hex = value.replacingOccurrences(of: "-", with: "")
        return hex.count == 32 && hex.allSatisfy { $0.isHexDigit }
    }

    private static func derivedUUID(from path: String) -> String {
        let name = (path as NSString).deletingPathExtension
        let normalized = name.uppercased().replacingOccurrences(of: "-", with: "")
        if normalized.count >= 32 {
            let start = normalized.index(normalized.startIndex, offsetBy: normalized.count - 32)
            let suffix = String(normalized[start...])
            if suffix.allSatisfy { $0.isHexDigit } { return suffix }
        }
        // Fall back to a deterministic hash of the path.
        var hash: UInt64 = 1469598103934665603
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llX", hash)
    }

}
