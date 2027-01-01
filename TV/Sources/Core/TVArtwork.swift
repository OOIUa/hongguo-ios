// SPDX-License-Identifier: GPL-3.0-only
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum TVArtwork {
    static func url(_ raw: Any?) -> URL? {
        guard let string = raw as? String else { return nil }
        let clean = string.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let address = ProtocolJSON.safeImageURL(clean), let url = URL(string: address),
              url.password == nil else { return nil }
        return url
    }

    static func searchCover(_ rows: [[String: Any]]) -> String {
        for row in rows {
            for key in ["cover", "series_cover", "cover_url", "series_cover_url", "thumb_url", "poster_url"] {
                guard let value = row[key] else { continue }
                if let match = url(value) { return match.absoluteString }
                let object = ProtocolJSON.dictionary(value)
                if let match = url(object["url"]) { return match.absoluteString }
                for candidate in ProtocolJSON.array(object["url_list"]).prefix(5) {
                    if let match = url(candidate) { return match.absoluteString }
                }
            }
        }
        return ""
    }

    static let maxBytes = 6 * 1024 * 1024
    private static let cdn = TVPublicCatalog.session(connections: 4)

    static func bytes(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 9)
        request.setValue("image/jpeg,image/png,image/webp,image/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await cdn.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw TVNetworkIssue.invalidImage }
        TVDiagnostics.log("cover", "http=\(http.statusCode) bytes=\(data.count)")
        try TVNetworkIssue.checkResponse(http, empty: data.isEmpty)
        guard data.count <= maxBytes, http.mimeType?.hasPrefix("text/") != true else { throw TVNetworkIssue.invalidImage }
        return data
    }

    /// At most one transient retry, then a different cover published on the matching public page.
    static func load<Image>(card: Drama, allowLookup: Bool,
                            download: (URL) async throws -> Image,
                            lookup: (String) async throws -> URL?) async throws -> Image {
        let original = url(card.coverURL)
        if let original {
            for attempt in 1...2 {
                try Task.checkCancellation()
                do { return try await download(original) }
                catch {
                    try Task.checkCancellation()
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                    TVDiagnostics.log("cover", "attempt=\(attempt) error=\(TVDiagnostics.code(error))")
                    if attempt == 1 && TVNetworkIssue.transient(error) {
                        try await Task.sleep(nanoseconds: 350_000_000)
                        continue
                    }
                    if let issue = error as? TVNetworkIssue, [.http(401), .http(429), .retryLater].contains(issue) { throw error }
                    if !allowLookup || (error as? URLError)?.code == .notConnectedToInternet { throw error }
                    break
                }
            }
        }
        try Task.checkCancellation()
        guard allowLookup, ProtocolJSON.identifier(card.id) != nil,
              let fresh = try await lookup(card.id), fresh != original else { throw TVNetworkIssue.invalidImage }
        try Task.checkCancellation()
        let image = try await download(fresh)
        TVDiagnostics.log("cover", "source=public-page")
        return image
    }
}
