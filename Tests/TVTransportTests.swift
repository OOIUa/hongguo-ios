// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main struct TVTransportTests {
    static func main() async throws {
        let sample = """
        <root><device><friendlyName>客厅电视</friendlyName><serviceList>
        <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/av/control</controlURL></service>
        </serviceList></device></root>
        """
        let location = URL(string: "http://192.168.1.8:8888/upnp/device.xml")!
        let target = try DLNADevice.parse(TVXML.decode(Data(sample.utf8)), location: location)
        precondition(target.name == "客厅电视" && target.endpoint.absoluteString == "http://192.168.1.8:8888/av/control")
        for bad in ["http://example.com/", "http://127.0.0.1/", "http://192.168.2.3:8080/", "https://192.168.1.8/"] {
            let redirected = sample.replacingOccurrences(of: "/av/control", with: bad)
            let invalid = try? DLNADevice.parse(TVXML.decode(Data(redirected.utf8)), location: location)
            precondition(invalid == nil)
        }
        precondition(DLNADevice.seconds("00:01:09.30") == 69.3)
        precondition(DLNADevice.seconds("00:60:02") == nil)
        for header in ["bytes=-0", "bytes=1-2,4-5", "bytes=1000-", "items=2-3", "bytes=10-4"] {
            precondition(TVByteRequest("GET /a HTTP/1.1\r\nRange: \(header)", path: "/a", length: 1000) == nil)
        }
        let data = Data((0..<380000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let server = try TVMediaServer(peer: "127.0.0.1", length: data.count) { offset, count in
            data.subdata(in: offset..<(offset + count))
        }
        let address = try await server.start(local: "127.0.0.1")
        let url = URL(string: address)!
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func fetch(_ method: String, _ range: String? = nil, override: URL? = nil) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: override ?? url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            request.httpMethod = method
            request.setValue(range, forHTTPHeaderField: "Range")
            let (bytes, response) = try await client.data(for: request)
            return (bytes, response as! HTTPURLResponse)
        }
        let head = try await fetch("HEAD")
        precondition(head.0.isEmpty && head.1.statusCode == 200 && head.1.value(forHTTPHeaderField: "Content-Length") == String(data.count))
        let all = try await fetch("GET")
        precondition(all.0 == data)
        let middle = try await fetch("GET", "bytes=131070-287003")
        precondition(middle.1.statusCode == 206 && middle.0 == data.subdata(in: 131070..<287004))
        let suffix = try await fetch("GET", "bytes=-11")
        precondition(suffix.0 == data.suffix(11))
        let invalid = try await fetch("GET", override: url.deletingLastPathComponent().appendingPathComponent("different.mp4"))
        precondition(invalid.1.statusCode == 416 && invalid.0.isEmpty)
        server.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        let stale = try? await fetch("GET")
        precondition(stale == nil)
        print("PASS: DLNA description, device isolation, HEAD, GET, byte ranges, stale path and listener shutdown.")
    }
}
