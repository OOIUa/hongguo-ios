// SPDX-License-Identifier: GPL-3.0-only
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// TVShowRecovery owns the retry budget. Each call here sends the original request once.
enum TVCatalogueTransport {
    @TaskLocal static var attempt: Int = 0
    @TaskLocal static var manual = false

    static func send(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        var request = request
        if manual { request.cachePolicy = .reloadIgnoringLocalCacheData }
        // Do not make a manual retry reuse the original pooled connection
        // until a third attempt that a slow response may never reach.
        let fresh = attempt == 3 || (manual && attempt == 1)
        let client = fresh
            ? URLSession(configuration: session.configuration, delegate: TVNoRedirect(), delegateQueue: nil)
            : session
        defer { if fresh { client.finishTasksAndInvalidate() } }

        #if DEBUG
        let trace = Trace()
        #endif
        let result: (Data, URLResponse)
        do {
            #if DEBUG
            result = try await client.data(for: request, delegate: trace)
            #else
            result = try await client.data(for: request)
            #endif
        } catch {
            #if DEBUG
            trace.log(attempt: attempt, fresh: fresh, error: error)
            #endif
            try Task.checkCancellation()
            throw error
        }
        #if DEBUG
        trace.log(attempt: attempt, fresh: fresh, response: result.1, bytes: result.0.count)
        #endif
        try Task.checkCancellation()
        return result
    }

    #if DEBUG
    /// Keep only fixed labels and numbers. Task metrics themselves contain private request data.
    private final class Trace: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var counters = "proto=unknown reused=unknown sent=unknown received=unknown decoded=unknown"

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        #if canImport(Darwin)
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let last = metrics.transactionMetrics.last else { return }
            let proto: String
            switch last.networkProtocolName {
            case "http/1.0": proto = "http/1.0"
            case "http/1.1": proto = "http/1.1"
            case "h2": proto = "h2"
            case "h3": proto = "h3"
            case nil: proto = "unknown"
            default: proto = "other"
            }
            func count(_ value: Int64) -> String { value < 0 ? "unknown" : String(value) }
            let summary = "proto=\(proto) reused=\(last.isReusedConnection)"
                + " sent=\(count(last.countOfRequestBodyBytesSent))"
                + " received=\(count(last.countOfResponseBodyBytesReceived))"
                + " decoded=\(count(last.countOfResponseBodyBytesAfterDecoding))"
            lock.lock()
            counters = summary
            lock.unlock()
        }
        #endif

        private func encoding(_ response: HTTPURLResponse?) -> String {
            guard let response else { return "unknown" }
            switch response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() {
            case nil: return "none"
            case "identity": return "identity"
            case "gzip": return "gzip"
            case "br": return "br"
            case "deflate": return "deflate"
            case "zstd": return "zstd"
            default: return "other"
            }
        }

        func log(attempt: Int, fresh: Bool, response: URLResponse? = nil, bytes: Int? = nil, error: Error? = nil) {
            let http = response as? HTTPURLResponse
            let status = http.map { String($0.statusCode) } ?? "unknown"
            let length = http?.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init)
            let failure: String
            if let url = error as? URLError { failure = "url\(url.errorCode)" }
            else if error is CancellationError { failure = "cancelled" }
            else { failure = error == nil ? "none" : "other" }
            lock.lock()
            let transaction = counters
            lock.unlock()
            TVDiagnostics.log("catalogue-transport",
                "attempt=\(attempt) freshSession=\(fresh) http=\(status)"
                + " length=\(length.map(String.init) ?? "unknown") encoding=\(encoding(http))"
                + " bytes=\(bytes.map(String.init) ?? "unknown") \(transaction) error=\(failure)")
        }
    }
    #endif
}
