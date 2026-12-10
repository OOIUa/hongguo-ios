// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Local, best-effort storage for the anonymous identity proven by native playback.
struct PlaybackIdentityStore {
    static var applicationFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo/AnonymousPlayback", isDirectory: true)
            .appendingPathComponent("identity-v1.json")
    }

    static var recommendationFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo/AnonymousPlayback", isDirectory: true)
            .appendingPathComponent("recommendation-identity-v1.json")
    }

    let file: URL

    private struct Record: Codable {
        let deviceID: String
        let installID: String
        let cdid: String
        let appDeviceCookie: String
        let egdi: String

        init(_ identity: RegisteredIdentity) {
            deviceID = identity.deviceID
            installID = identity.installID
            cdid = identity.cdid
            appDeviceCookie = identity.appDeviceCookie
            egdi = identity.egdi
        }

        var identity: RegisteredIdentity? {
            guard ProtocolJSON.identifier(deviceID) != nil, ProtocolJSON.identifier(installID) != nil,
                  UUID(uuidString: cdid) != nil, hasDeviceCookiesOnly else { return nil }
            return RegisteredIdentity(deviceID: deviceID, installID: installID, cdid: cdid,
                                      appDeviceCookie: appDeviceCookie, egdi: egdi)
        }

        private var hasDeviceCookiesOnly: Bool {
            guard !appDeviceCookie.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
            return appDeviceCookie.split(separator: ";").allSatisfy { part in
                let fields = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return fields.count == 2 && PlaybackRegistration.deviceCookieNames.contains(fields[0].trimmingCharacters(in: .whitespaces))
            }
        }
    }

    private func read() -> Record? {
        guard let bytes = try? Data(contentsOf: file, options: .mappedIfSafe), bytes.count <= 64 * 1024 else { return nil }
        return try? JSONDecoder().decode(Record.self, from: bytes)
    }

    func load() -> RegisteredIdentity? { read()?.identity }

    func save(_ identity: RegisteredIdentity) {
        let record = Record(identity)
        guard record.identity != nil, let bytes = try? JSONEncoder().encode(record), bytes.count <= 64 * 1024 else { return }
        do {
            var folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            #if os(iOS)
            try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try bytes.write(to: file, options: .atomic)
            #endif
        } catch { /* The usable identity stays available in memory. */ }
    }

    func remove(_ identity: RegisteredIdentity) {
        guard let record = read(), record.deviceID == identity.deviceID, record.installID == identity.installID,
              record.cdid == identity.cdid else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
