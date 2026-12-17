// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Result of one hotd0g route attempt.
struct Hotd0gGrant {
    let ok: Bool
    let route: String
    let resolvedPath: String
    let tokenClass: String
    let detail: String
    /// Extra route-level diagnostics (e.g. why the earlier route failed).
    var diagnostics: [String] = []

    var summary: String {
        let state = ok ? "已拿到沙盒扩展" : "失败"
        var text = "\(route)：\(state) \(resolvedPath.isEmpty ? "-" : resolvedPath) [\(tokenClass)] \(detail)"
        if !diagnostics.isEmpty {
            text += "\n" + diagnostics.joined(separator: "\n")
        }
        return text
    }
}

/// Wraps the Objective-C hotd0g shim (lostfnm/hotd0g) and turns its dictionary-shaped
/// results into Swift values. The shim gets a sandbox extension minted by siriactionsd
/// through `resolveBookmarkData:`, then widens it with the PhotosFileProvider path
/// traversal or the LocalStorage `fid=<inode>` namespace.
enum Hotd0g {
    /// The three roots the chain can reach as the mobile user.
    static let containersRoot = "/private/var/mobile/Containers"
    static let mediaRoot = "/private/var/mobile/Media"
    static let libraryRoot = "/private/var/mobile/Library"

    /// Opens the XPC connection to `com.apple.siri.VoiceShortcuts.xpc` and runs the
    /// harness control call so a silent daemon is reported as a failure.
    static func connect() -> (ok: Bool, control: String) {
        let r = dict(hd_connect())
        return (bool(r["ok"]), "\(r["control"] ?? "?")")
    }

    /// PhotosFileProvider traversal: grants a path under `Media` or `Containers`.
    static func grantPhotos(_ path: String) -> Hotd0gGrant {
        let r = dict(hd_photos_grant(path))
        return Hotd0gGrant(
            ok: bool(r["ok"]),
            route: "PhotosFileProvider",
            resolvedPath: string(r["url"]) ?? "",
            tokenClass: string(r["tokenClass"]) ?? "none",
            detail: failureDetail(r),
            diagnostics: routeDiagnostics(r)
        )
    }

    /// LocalStorage `fid=<inode>`: grants an arbitrary path under the mobile home.
    static func grantLocalStorage(_ path: String) -> Hotd0gGrant {
        let r = dict(hd_fid_grant(path))
        return Hotd0gGrant(
            ok: bool(r["ok"]),
            route: "LocalStorage fid=",
            resolvedPath: string(r["resolved"]) ?? "",
            tokenClass: string(r["tokenClass"]) ?? "none",
            detail: failureDetail(r),
            diagnostics: routeDiagnostics(r)
        )
    }

    /// Picks the cheapest route for a path. Media and Containers use the Photos
    /// traversal; everything else (Library, etc.) falls back to LocalStorage `fid=`.
    /// On failure both routes' errors are returned so the page shows why each failed.
    static func grantBestRoute(for path: String) -> Hotd0gGrant {
        let canonical = normalized(path)
        if canonical == mediaRoot || canonical.hasPrefix(mediaRoot + "/")
            || canonical.hasPrefix(containersRoot + "/") {
            let photos = grantPhotos(canonical)
            if photos.ok { return photos }
            let local = grantLocalStorage(canonical)
            if local.ok { return local }
            var merged = local
            merged.diagnostics = [
                "① PhotosFileProvider：\(photos.detail.isEmpty ? "无详情" : photos.detail)",
                "② LocalStorage fid=：\(local.detail.isEmpty ? "无详情" : local.detail)"
            ] + photos.diagnostics + local.diagnostics
            return merged
        }
        return grantLocalStorage(canonical)
    }

    /// Grants the whole Media root so the sandbox extension covers DCIM and all
    /// photo/video files below it.
    static func grantPhotosLibrary() -> Hotd0gGrant {
        grantBestRoute(for: mediaRoot)
    }

    /// Runs the full chain and returns a human-readable report so a failure can be
    /// diagnosed on device without a debugger.
    static func diagnose() -> String {
        var lines: [String] = []
        let identity = dict(hd_identity())
        lines.append("设备：\(string(identity["machine"]) ?? "?") · iOS \(string(identity["os"]) ?? "?") (\(string(identity["build"]) ?? "?")) · uid=\(identity["uid"] ?? "?") · bundle=\(string(identity["bundleID"]) ?? "?")")

        let conn = Hotd0g.connect()
        lines.append("① XPC 连接：ok=\(conn.ok) control=\(conn.control)")
        guard conn.ok else { return lines.joined(separator: "\n") }

        for (name, root) in [("Media（相册）", mediaRoot), ("Containers", containersRoot), ("Library", libraryRoot)] {
            let s = dict(hd_status(root))
            lines.append("目标 \(name)：存在=\(bool(s["exists"])) 可读=\(bool(s["readable"])) 可列=\(bool(s["listable"])) errno=\(s["errnoValue"] ?? "?")")
        }

        let photos = grantPhotos(mediaRoot)
        lines.append("② PhotosFileProvider：ok=\(photos.ok) path=\(photos.resolvedPath) token=\(photos.tokenClass) detail=\(photos.detail)")
        lines.append(contentsOf: photos.diagnostics.map { "   \($0)" })

        let local = grantLocalStorage(mediaRoot)
        lines.append("③ LocalStorage fid=：ok=\(local.ok) path=\(local.resolvedPath) token=\(local.tokenClass) detail=\(local.detail)")
        lines.append(contentsOf: local.diagnostics.map { "   \($0)" })

        return lines.joined(separator: "\n")
    }

    // MARK: - Photo listing

    /// Returns regular files below `directory` that look like images or videos,
    /// recursively, without following symlinks. Bounded by `limit`.
    static func photoFiles(in directory: String, limit: Int = 2000) -> [String] {
        var out: [String] = []
        var stack = [directory]
        while let dir = stack.popLast() {
            guard let r = hd_list(dir) as? [String: Any],
                  bool(r["ok"]) else { continue }
            let entries = r["entries"] as? [[String: Any]] ?? []
            for e in entries {
                let name = string(e["name"]) ?? ""
                let full = dir == "/" ? "/" + name : dir + "/" + name
                if bool(e["isDir"]) {
                    stack.append(full)
                } else if bool(e["isLink"]) {
                    continue
                } else if isPhotoOrVideo(name) {
                    out.append(full)
                    if out.count >= limit { return out }
                }
            }
        }
        return out
    }

    /// Reads `maxBytes` at `offset` from a path the extension already covers.
    static func read(_ path: String, offset: UInt64 = 0, maxBytes: UInt64 = 64 * 1024) -> Data? {
        let r = dictOptional(hd_read(path, offset, maxBytes)) ?? [:]
        guard bool(r["ok"]) else { return nil }
        return r["data"] as? Data
    }

    /// Copies a file outside the sandbox into the app's Documents/ImportedPhotos
    /// directory by reading it in 4 MB chunks through the shim.
    @discardableResult
    static func copyToAppDocuments(_ path: String) -> String? {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let destDir = docs.appendingPathComponent("ImportedPhotos", isDirectory: true)
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let dest = destDir.appendingPathComponent((path as NSString).lastPathComponent)
        let chunk: UInt64 = 4 * 1024 * 1024
        var offset: UInt64 = 0
        _ = FileManager.default.createFile(atPath: dest.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: dest) else { return nil }
        defer { try? handle.close() }
        while true {
            guard let r = dictOptional(hd_read(path, offset, chunk)), bool(r["ok"]),
                  let data = r["data"] as? Data else { return nil }
            if data.isEmpty { break }
            do { try handle.write(contentsOf: data) } catch { return nil }
            offset += UInt64(data.count)
            if data.count < Int(chunk) { break }
        }
        return dest.path
    }

    /// Writes data to a path the extension already covers (simple full-file write).
    @discardableResult
    static func write(_ path: String, data: Data) -> Bool {
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func isPhotoOrVideo(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && mediaExtensions.contains(ext)
    }

    private static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp", "dng", "raw",
        "mov", "mp4", "m4v", "avi", "mkv", "3gp"
    ]

    // MARK: - Helpers

    /// Canonical `/private/...` form. Avoid trusting `standardizingPath` alone: it can
    /// map `/private/var/...` to `/var/...`, which would make every prefix check fail
    /// and silently skip the Photos route.
    static func normalized(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        if p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }

    private static func dict(_ v: Any?) -> [String: Any] {
        v as? [String: Any] ?? [:]
    }

    private static func dictOptional(_ v: Any?) -> [String: Any]? {
        v as? [String: Any]
    }

    private static func bool(_ v: Any?) -> Bool {
        (v as? NSNumber)?.boolValue ?? (v as? Bool) ?? false
    }

    private static func string(_ v: Any?) -> String? {
        v as? String
    }

    private static func failureDetail(_ r: [String: Any]) -> String {
        if let e = string(r["error"]), !e.isEmpty { return e }
        if let d = string(r["detail"]), !d.isEmpty { return d }
        return ""
    }

    /// Extra per-route diagnostics from the shim's dictionary.
    private static func routeDiagnostics(_ r: [String: Any]) -> [String] {
        var parts: [String] = []
        if let s = string(r["state"]), !s.isEmpty { parts.append("state=\(s)") }
        if let s = string(r["stage"]), !s.isEmpty { parts.append("stage=\(s)") }
        if let s = string(r["provider"]), !s.isEmpty { parts.append("provider=\(s)") }
        if let s = string(r["resolvedPath"]), !s.isEmpty { parts.append("resolvedPath=\(s)") }
        if let s = string(r["standardizedResolvedPath"]), !s.isEmpty { parts.append("stdPath=\(s)") }
        if let e = string(r["error"]), !e.isEmpty { parts.append("error=\(e)") }
        if let d = string(r["detail"]), !d.isEmpty { parts.append("detail=\(d)") }
        if let v = r["urlMatches"] { parts.append("urlMatches=\(v)") }
        if let v = r["afterOpenError"] { parts.append("afterOpenError=\(v)") }
        if let v = r["beforeOpenError"] { parts.append("beforeOpenError=\(v)") }
        if let v = r["newOpenAccess"] { parts.append("newOpenAccess=\(v)") }
        return parts.isEmpty ? [] : [parts.joined(separator: " ")]
    }
}
