// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin

struct DLNADevice: Identifiable, Hashable, Sendable {
    let name: String
    let endpoint: URL
    let service: String
    var id: URL { endpoint }
    var ip: String { endpoint.host ?? "" }

    static func privateHost(_ host: String) -> Bool {
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = fields.compactMap { UInt8($0) }
        guard fields.count == 4, octets.count == 4, octets.map(String.init).joined(separator: ".") == host else { return false }
        return octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 169 && octets[1] == 254)
    }
    static func allowed(_ url: URL, peer: String? = nil) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host, privateHost(host),
              let port = UInt16(exactly: url.port ?? 80), port > 0, url.user == nil, url.password == nil,
              url.fragment == nil, peer == nil || peer == host else { return false }
        return true
    }

    static func route(to host: String? = nil) -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var item = head
        while let current = item {
            defer { item = current.pointee.ifa_next }
            let interface = current.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  String(cString: interface.ifa_name).hasPrefix("en"), let mask = interface.ifa_netmask else { continue }
            let local = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if let host {
                var peer = in_addr()
                guard privateHost(host), inet_pton(AF_INET, host, &peer) == 1, netmask != 0,
                      local.s_addr & netmask == peer.s_addr & netmask, peer.s_addr != local.s_addr,
                      peer.s_addr & ~netmask != 0, peer.s_addr & ~netmask != ~netmask else { continue }
            }
            var address = local
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil {
                let string = String(cString: buffer)
                if privateHost(string) { return string }
            }
        }
        return nil
    }
    static func discover() async -> [URL] {
        await Task.detached(priority: .utility) {
            guard let local = route() else { return [] }
            let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard socket >= 0 else { return [] }
            defer { Darwin.close(socket) }
            var address = in_addr()
            guard inet_pton(AF_INET, local, &address) == 1 else { return [] }
            _ = setsockopt(socket, IPPROTO_IP, IP_MULTICAST_IF, &address, socklen_t(MemoryLayout<in_addr>.size))
            var ttl: UInt8 = 1
            _ = setsockopt(socket, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = UInt16(1900).bigEndian
            inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr)
            for target in ["device:MediaRenderer:1", "service:AVTransport:1"] {
                let line = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:\(target)\r\n\r\n"
                _ = withUnsafePointer(to: &dest) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        line.withCString { sendto(socket, $0, line.utf8.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                    }
                }
            }
            var urls = Set<URL>()
            var data = [UInt8](repeating: 0, count: 8192)
            let end = ProcessInfo.processInfo.systemUptime + 2.7
            while ProcessInfo.processInfo.systemUptime < end, urls.count < 16 {
                var pollfd = Darwin.pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
                guard poll(&pollfd, 1, 200) > 0 else { continue }
                var peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &peer) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(socket, &data, 8192, 0, $0, &size) }
                }
                guard n > 0 else { continue }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &peer.sin_addr, &buf, socklen_t(buf.count)) != nil else { continue }
                let ip = String(cString: buf)
                let lines = String(decoding: data.prefix(n), as: UTF8.self).components(separatedBy: "\r\n")
                guard lines.first?.hasPrefix("HTTP/1.1 200") == true,
                      let line = lines.first(where: { $0.lowercased().hasPrefix("location:") }),
                      let url = URL(string: String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)),
                      allowed(url, peer: ip), route(to: ip) != nil else { continue }
                urls.insert(url)
            }
            return Array(urls)
        }.value
    }

    static func resolve(_ location: URL) async throws -> Self {
        guard allowed(location), let host = location.host, route(to: host) != nil else { throw TVError.address }
        let xml = try await request(URLRequest(url: location))
        return try parse(xml, location: location)
    }

    static func parse(_ xml: TVXML, location: URL) throws -> Self {
        guard allowed(location), let pair = xml.services.first(where: {
            $0.0 == "urn:schemas-upnp-org:service:AVTransport:1" || $0.0 == "urn:schemas-upnp-org:service:AVTransport:2"
        }) else { throw TVError.unsupported }
        let base = xml.values["URLBase"].flatMap { URL(string: $0) } ?? location
        guard let url = URL(string: pair.1, relativeTo: base)?.absoluteURL, allowed(url, peer: location.host) else { throw TVError.address }
        let name = xml.values["friendlyName"].flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? "DLNA 电视"
        return Self(name: name, endpoint: url, service: pair.0)
    }

    @discardableResult func action(_ name: String, _ args: String = "") async throws -> [String: String] {
        guard Self.allowed(endpoint), Self.route(to: ip) != nil else { throw TVError.address }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(service)#\(name)\"", forHTTPHeaderField: "SOAPAction")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(name) xmlns:u="\(service)"><InstanceID>0</InstanceID>\(args)</u:\(name)></s:Body></s:Envelope>
        """.utf8)
        let result = try await Self.request(req)
        guard result.values["Fault"] == nil else { throw TVError.unsupported }
        return result.values
    }
    func play() async throws { try await action("Play", "<Speed>1</Speed>") }
    func seek(_ position: Double) async throws {
        let seconds = max(0, Int(min(86400, position)))
        let time = String(format: "%02d:%02d:%02d", seconds/3600, seconds/60%60, seconds%60)
        try await action("Seek", "<Unit>REL_TIME</Unit><Target>\(time)</Target>")
    }
    static func seconds(_ time: String?) -> Double? {
        guard let items = time?.split(separator: ":"), items.count == 3, let hours = Int(items[0]), let minutes = Int(items[1]),
              (0...24).contains(hours), (0..<60).contains(minutes), let s = Double(items[2]), s >= 0, s < 60 else { return nil }
        return Double(hours * 3600 + minutes * 60) + s
    }
    private static func request(_ request: URLRequest) async throws -> TVXML {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: TVNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), http.expectedContentLength < 524288 else { throw TVError.unsupported }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 524288 else { throw TVError.unsupported }
            data.append(byte)
        }
        return try TVXML.decode(data)
    }
}

private final class TVNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum TVError: Error { case address, unsupported, network, stale }

final class TVXML: NSObject, XMLParserDelegate {
    var values = [String: String]()
    var services = [(String, String)]()
    private var characters = ""
    static func decode(_ data: Data) throws -> TVXML {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\u{0}"),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"), !text.localizedCaseInsensitiveContains("<!ENTITY") else { throw TVError.unsupported }
        let parser = XMLParser(data: data)
        let result = TVXML()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = result
        guard parser.parse() else { throw TVError.unsupported }
        return result
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        characters = ""
        if elementName == "service" { values["serviceType"] = nil; values["controlURL"] = nil }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { characters += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = characters.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "service", let service = values["serviceType"], let path = values["controlURL"], !path.isEmpty {
            services.append((service, path))
        }
        if values[name] == nil { values[name] = text }
        characters = ""
    }
}

struct TVByteRequest {
    let head: Bool
    let partial: Bool
    let range: Range<Int>
    init?(_ request: String, path: String, length: Int) {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard length > 0, parts.count == 3, parts[1] == Substring(path), parts[0] == "GET" || parts[0] == "HEAD" else { return nil }
        head = parts[0] == "HEAD"
        let ranges = lines.filter { $0.lowercased().hasPrefix("range:") }
        guard let line = ranges.first else { partial = false; range = 0..<length; return }
        let value = line.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased()
        guard ranges.count == 1, value.hasPrefix("bytes=") else { return nil }
        let fields = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        partial = true
        if fields[0].isEmpty {
            guard let suffix = Int(fields[1]), suffix > 0 else { return nil }
            range = (length - min(length, suffix))..<length
        } else {
            guard let start = Int(fields[0]), start >= 0, start < length else { return nil }
            if fields[1].isEmpty { range = start..<length }
            else {
                guard let end = Int(fields[1]), end >= start else { return nil }
                range = start..<(min(end, length - 1) + 1)
            }
        }
    }
}
