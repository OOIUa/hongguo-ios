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
        let uuid = (photo.assetName as NSString).deletingPathExtension
        let filename = (thumbPath as NSString).lastPathComponent
        var components = URLComponents(url: baseURL.appendingPathComponent("api/assets/\(deviceId)/\(uuid)"), resolvingAgainstBaseURL: false)!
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
}
