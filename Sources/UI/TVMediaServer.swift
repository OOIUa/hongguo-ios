// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network

/// An isolated per-episode listener. The selected TV is the only permitted client.
final class TVMediaServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "hongguo.dlna.media")
    private let listener: NWListener
    private let path = "/\(UUID().uuidString)/video.mp4"
    private let length: Int
    private let peer: String
    private let read: @Sendable (Int, Int) async throws -> Data
    private let cleanup: @Sendable () async -> Void
    private var running = true
    private var connections = [ObjectIdentifier: NWConnection]()
    private var transfers = [ObjectIdentifier: Task<Void, Never>]()
    private var startWaiter: CheckedContinuation<String, Error>?

    init(peer: String, length: Int, read: @escaping @Sendable (Int, Int) async throws -> Data,
         cleanup: @escaping @Sendable () async -> Void = {}) throws {
        self.length = length
        self.peer = peer
        self.read = read
        self.cleanup = cleanup
        let tcp = NWParameters.tcp
        tcp.prohibitedInterfaceTypes = [.cellular]
        listener = try NWListener(using: tcp)
    }

    #if os(iOS)
    static func make(for device: DLNADevice, drama: Drama, episode: Episode, quality: String, offline: Bool) async throws -> TVMediaServer {
        if let file = await DownloadLibrary.shared.local(drama, episode)?.0 {
            let total = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard total > 0 else { throw TVError.stale }
            return try Self(peer: device.ip, length: total) { offset, count in
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset))
                return try handle.read(upToCount: count) ?? Data()
            }
        }
        guard !offline else { throw TVError.stale }
        let track = try await DramaAPI.shared.track(episodeID: episode.id, seriesID: drama.id, quality: quality,
                                                    isAlbumEpisode: episode.isAlbumEpisode)
        let stream = try await ProgressiveSource.open(track: track, episodeID: episode.id)
        do {
            try Task.checkCancellation()
            return try Self(peer: device.ip, length: await stream.metrics().length,
                            read: { try await stream.read(at: $0, count: $1) }, cleanup: { await stream.close() })
        } catch { await stream.close(); throw error }
    }

    #endif

    func start(local: String) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard running else { continuation.resume(throwing: CancellationError()); return }
                    startWaiter = continuation
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard let port = self.listener.port else { self.close(); return }
                            self.startWaiter?.resume(returning: "http://\(local):\(port.rawValue)\(self.path)")
                            self.startWaiter = nil
                        case .failed, .cancelled: self.close()
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 6) { [weak self] in
                        if self?.startWaiter != nil { self?.close() }
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    func stop() { queue.async { [self] in close() } }
    private func close() {
        guard running else { return }
        running = false
        startWaiter?.resume(throwing: TVError.network)
        startWaiter = nil
        listener.cancel()
        for task in transfers.values { task.cancel() }
        for client in connections.values { client.cancel() }
        transfers.removeAll()
        connections.removeAll()
        Task { [cleanup] in await cleanup() }
    }

    private func accept(_ client: NWConnection) {
        guard running, connections.count < 6, case let .hostPort(host, _) = client.endpoint,
              let expected = IPv4Address(peer) else { client.cancel(); return }
        let matches: Bool
        switch host {
        case .ipv4(let ip): matches = ip.rawValue == expected.rawValue
        case .ipv6(let ip): matches = ip.rawValue == Data(repeating: 0, count: 10) + Data([255, 255]) + expected.rawValue
        default: matches = false
        }
        guard matches else { client.cancel(); return }
        let key = ObjectIdentifier(client)
        connections[key] = client
        client.stateUpdateHandler = { [weak self, weak client] state in
            switch state {
            case .cancelled, .failed:
                self?.transfers.removeValue(forKey: key)?.cancel()
                self?.connections[key] = nil
                client?.cancel()
            default: break
            }
        }
        client.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self, weak client] in
            if self?.transfers[key] == nil { client?.cancel() }
        }
        receive(client, prefix: Data())
    }

    private func receive(_ client: NWConnection, prefix: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
            guard let self, self.running, let chunk, !chunk.isEmpty, error == nil else { client.cancel(); return }
            let data = prefix + chunk
            guard data.count <= 16384 else { client.cancel(); return }
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete { self.receive(client, prefix: data) } else { client.cancel() }
                return
            }
            let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            let key = ObjectIdentifier(client)
            self.transfers[key] = Task { [read = self.read, path = self.path, length = self.length] in
                defer { client.cancel() }
                guard let request = TVByteRequest(header, path: path, length: length) else {
                    try? await Self.send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8), client)
                    return
                }
                let slice = request.range
                let status = request.partial ? "206 Partial Content" : "200 OK"
                var response = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: \(slice.count)\r\n"
                if request.partial { response += "Content-Range: bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(length)\r\n" }
                response += "transferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: DLNA.ORG_OP=01;DLNA.ORG_CI=0\r\nConnection: close\r\n\r\n"
                do {
                    try await Self.send(Data(response.utf8), client)
                    if request.head { return }
                    var offset = slice.lowerBound
                    while offset < slice.upperBound {
                        try Task.checkCancellation()
                        let count = min(128 * 1024, slice.upperBound - offset)
                        let block = try await read(offset, count)
                        guard block.count == count else { return }
                        try await Self.send(block, client)
                        offset += count
                    }
                } catch { return }
            }
        }
    }
    private static func send(_ data: Data, _ client: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            client.send(content: data, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) } else { reply.resume() }
            })
        }
    }
}
