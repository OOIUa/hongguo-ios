// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3

/// One photo or video file found under the Media root.
struct Hotd0gPhoto: Identifiable, Hashable {
    /// Path of the thumbnail used in the list (or the original when no thumbnail).
    let path: String
    /// Local original path, when one exists.
    let originalPath: String?
    /// Original asset file name, used for display (e.g. UUID.HEIC).
    let assetName: String
    let isVideo: Bool
    let isHidden: Bool
    /// True when only a thumbnail is available (original not downloaded).
    let isDerivative: Bool

    init(path: String,
         originalPath: String? = nil,
         assetName: String? = nil,
         isVideo: Bool,
         isHidden: Bool,
         isDerivative: Bool = false) {
        self.path = path
        self.originalPath = originalPath
        self.assetName = assetName ?? (path as NSString).lastPathComponent
        self.isVideo = isVideo
        self.isHidden = isHidden
        self.isDerivative = isDerivative
    }

    var id: String { path }
    var name: String { assetName }
    var isLivePhotoVideo: Bool { isVideo && !path.contains("/DCIM/") }

    /// Badge shown in the list, e.g. "已隐藏" or "缩略图".
    var sourceLabel: String {
        if isDerivative { return isHidden ? "已隐藏·缩略图" : "缩略图" }
        return isHidden ? "已隐藏" : ""
    }

    /// Path relative to `Media` for display in the list.
    var relativeName: String {
        let p = originalPath ?? path
        return p.hasPrefix(Hotd0g.mediaRoot + "/") ? String(p.dropFirst(Hotd0g.mediaRoot.count + 1)) : p
    }
}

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
            lines.append(contentsOf: grantReport(name: name, root: root))
        }

        let photos = grantPhotos(mediaRoot)
        lines.append("② PhotosFileProvider：ok=\(photos.ok) path=\(photos.resolvedPath) token=\(photos.tokenClass) detail=\(photos.detail)")
        lines.append(contentsOf: photos.diagnostics.map { "   \($0)" })

        let local = grantLocalStorage(mediaRoot)
        lines.append("③ LocalStorage fid=：ok=\(local.ok) path=\(local.resolvedPath) token=\(local.tokenClass) detail=\(local.detail)")
        lines.append(contentsOf: local.diagnostics.map { "   \($0)" })

        lines.append(contentsOf: hiddenDiagnostics())
        lines.append(contentsOf: photoSourceDiagnostics())
        lines.append(contentsOf: libraryDiagnostics())

        return lines.joined(separator: "\n")
    }

    /// ⑥ Thumbnails/V2 structure check (compact; no full Library dump).
    private static func libraryDiagnostics() -> [String] {
        var lines: [String] = ["⑥ 缩略图结构："]
        let v2 = mediaRoot + "/PhotoData/Thumbnails/V2"
        let vs = dict(hd_status(v2))
        lines.append("   Thumbnails/V2：存在=\(bool(vs["exists"])) 可读=\(bool(vs["readable"])) 可列=\(bool(vs["listable"]))")
        let vr = dict(hd_list(v2))
        if let entries = vr["entries"] as? [[String: Any]], bool(vr["ok"]) {
            let names = entries.prefix(20).map { e -> String in
                let n = string(e["name"]) ?? "?"
                return bool(e["isDir"]) ? n + "/" : n
            }
            lines.append("     顶层条目 \(entries.count) 项，前 20：\(names.joined(separator: ", "))")
            if let firstDir = entries.first(where: { bool($0["isDir"]) }),
               let dn = string(firstDir["name"]) {
                let sub = v2 + "/" + dn
                let sr = dict(hd_list(sub))
                if let subEntries = sr["entries"] as? [[String: Any]], bool(sr["ok"]) {
                    let sn = subEntries.prefix(10).map { string($0["name"]) ?? "?" }
                    lines.append("     \(dn) 下 \(subEntries.count) 项，样例：\(sn.joined(separator: ", "))")
                } else {
                    lines.append("     \(dn) 列举失败 errno=\((sr["errnoValue"] as? NSNumber)?.intValue ?? -1)")
                }
            }
        } else {
            lines.append("     列举失败 errno=\((vr["errnoValue"] as? NSNumber)?.intValue ?? -1)")
        }
        // Descend into both V2 subtrees to find leaf files and naming style.
        for sub in [v2 + "/PhotoData", v2 + "/DCIM/101APPLE"] {
            lines.append(contentsOf: v2SubtreeSamples(root: sub, depth: 3, maxLeaves: 12))
        }
        return lines
    }

    /// Walks a Thumbnails/V2 subtree and reports directories + leaf file samples.
    private static func v2SubtreeSamples(root: String, depth: Int, maxLeaves: Int) -> [String] {
        var lines: [String] = []
        var leaves: [String] = []
        var dirs: [String] = []
        var queue: [(String, Int)] = [(root, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 4000, leaves.count < maxLeaves {
            let (dir, d) = queue.removeFirst()
            guard let r = hd_list(dir) as? [String: Any], bool(r["ok"]) else { continue }
            let entries = r["entries"] as? [[String: Any]] ?? []
            for e in entries {
                visited += 1
                if visited >= 4000 || leaves.count >= maxLeaves { break }
                let name = string(e["name"]) ?? ""
                let full = dir + "/" + name
                if bool(e["isDir"]) {
                    if d < depth { queue.append((full, d + 1)) }
                    if dirs.count < 8 {
                        dirs.append(full.replacingOccurrences(of: mediaRoot + "/", with: ""))
                    }
                } else if bool(e["isLink"]) {
                    continue
                } else if leaves.count < maxLeaves {
                    leaves.append(name)
                }
            }
        }
        lines.append("     子树 \(root.replacingOccurrences(of: mediaRoot + "/", with: ""))：")
        lines.append("       目录样例：\(dirs.joined(separator: ", "))")
        lines.append("       文件样例：\(leaves.joined(separator: ", "))")
        return lines
    }

    /// ⑤ Source tier summary: hidden originals → hidden derivatives → normal
    /// originals → normal derivatives → other thumbnails, matching `listPhotos`.
    private static func photoSourceDiagnostics() -> [String] {
        var lines: [String] = ["⑤ 图像来源分层："]
        let s = collectPhotoSources()
        lines.append("   已隐藏原片（本地存在）：\(s.hiddenOriginals.count)")
        lines.append("   已隐藏缩略图（原片缺失时兜底）：\(s.hiddenDerivatives.count)")
        lines.append("   普通原片（本地存在）：\(s.normalOriginals.count)")
        lines.append("   普通缩略图（原片缺失时兜底）：\(s.normalDerivatives.count)")
        lines.append("   其他缩略图：\(s.otherDerivatives.count)")
        lines.append("   缩略图索引条目：\(s.derivativeIndexCount)")
        if let first = s.hiddenOriginals.first { lines.append("   隐藏原片样例：\(first.original)") }
        if let first = s.hiddenDerivatives.first { lines.append("   隐藏缩略图样例：\(first.original)") }
        if let first = s.normalOriginals.first { lines.append("   普通原片样例：\(first.original)") }
        if let first = s.normalDerivatives.first { lines.append("   普通缩略图样例：\(first.original)") }
        return lines
    }

    /// Per-root report: pre-grant state, both grant routes and the post-grant
    /// readability/listability/error codes for Media, Containers and Library.
    private static func grantReport(name: String, root: String) -> [String] {
        var lines: [String] = ["目标 \(name)：\(root)"]
        let before = dict(hd_status(root))
        lines.append("   授权前：存在=\(bool(before["exists"])) 可读=\(bool(before["readable"])) 可列=\(bool(before["listable"])) errno=\(before["errnoValue"] ?? "?")")

        let photos = grantPhotos(root)
        lines.append("   PhotosFileProvider：ok=\(photos.ok) token=\(photos.tokenClass) detail=\(photos.detail.isEmpty ? "-" : photos.detail)")
        lines.append(contentsOf: photos.diagnostics.map { "      \($0)" })

        let local = grantLocalStorage(root)
        lines.append("   LocalStorage fid=：ok=\(local.ok) token=\(local.tokenClass) detail=\(local.detail.isEmpty ? "-" : local.detail)")
        lines.append(contentsOf: local.diagnostics.map { "      \($0)" })

        let after = dict(hd_status(root))
        var listErr = 0
        var listCount = -1
        let r = dict(hd_list(root))
        if bool(r["ok"]) {
            listCount = (r["entries"] as? [[String: Any]])?.count ?? -1
        } else {
            listErr = (r["errnoValue"] as? NSNumber)?.intValue ?? -1
        }
        lines.append("   授权后：存在=\(bool(after["exists"])) 可读=\(bool(after["readable"])) 可列=\(bool(after["listable"])) errno=\(after["errnoValue"] ?? "?") 列举ok=\(bool(r["ok"])) 条目=\(listCount) 列举errno=\(listErr)")
        return lines
    }

    /// Detailed report for the Photos.sqlite hidden-photo lookup, so a mismatch
    /// (missing files, different ZDIRECTORY format, extra hidden markers) can be
    /// identified from the on-device diagnostics.
    private static func hiddenDiagnostics() -> [String] {
        var lines: [String] = ["④ 隐藏相册诊断："]
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return lines }

        // 1. Inspect the DB files on the Media side before copying.
        for suffix in ["", "-wal", "-shm"] {
            let st = dict(hd_status(photosDatabase + suffix))
            lines.append("   Photos.sqlite\(suffix) 存在=\(bool(st["exists"])) 大小=\(st["size"] ?? "?")")
        }

        // 2. Copy and open.
        let dbURL = preparePhotosDatabase()
        guard let dbURL else {
            lines.append("   ✗ 数据库拷贝/打开失败")
            return lines
        }
        let db = openDatabase(dbURL)
        guard let db else {
            lines.append("   ✗ sqlite3_open 失败")
            return lines
        }
        defer { sqlite3_close(db) }

        // 3. Counts.
        lines.append("   总行数=\(scalarInt(db, "SELECT COUNT(*) FROM ZASSET"))")
        lines.append("   ZHIDDEN=1 计数=\(scalarInt(db, "SELECT COUNT(*) FROM ZASSET WHERE ZHIDDEN = 1"))")

        // 4. Which columns exist in ZASSET?
        let cols = tableColumns(db, "ZASSET")
        let interesting = ["ZDIRECTORY", "ZFILENAME", "ZHIDDEN", "ZTRASHEDSTATE", "ZVISIBILITYSTATE", "ZCLOUDASSETGUID", "ZUNIFORMTYPEIDENTIFIER"]
        let present = interesting.filter { cols.contains($0) }
        lines.append("   ZASSET 列: \(present.joined(separator: ", "))" + (cols.count > present.count ? " (还有 \(cols.count - present.count) 列未列出)" : ""))

        // 5. Sample hidden rows.
        let hasTrashed = cols.contains("ZTRASHEDSTATE")
        let hasVis = cols.contains("ZVISIBILITYSTATE")
        var sampleSQL = "SELECT ZDIRECTORY, ZFILENAME"
        if hasTrashed { sampleSQL += ", ZTRASHEDSTATE" }
        if hasVis { sampleSQL += ", ZVISIBILITYSTATE" }
        sampleSQL += " FROM ZASSET WHERE ZHIDDEN = 1 AND ZFILENAME IS NOT NULL LIMIT 10"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sampleSQL, -1, &stmt, nil) == SQLITE_OK {
            var i = 0
            var idx = 2
            let trashedIdx = hasTrashed ? idx : -1; if hasTrashed { idx += 1 }
            let visIdx = hasVis ? idx : -1
            while sqlite3_step(stmt) == SQLITE_ROW {
                let dir = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let file = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let trashed = trashedIdx >= 0 ? Int(sqlite3_column_int(stmt, Int32(trashedIdx))) : -1
                let vis = visIdx >= 0 ? Int(sqlite3_column_int(stmt, Int32(visIdx))) : -1
                let resolved = resolvedCandidates(dir: dir, file: file).first(where: { bool(hd_status($0)["exists"]) })
                lines.append("   [\(i)] dir=\(dir) file=\(file) trashed=\(trashed) vis=\(vis) exists=\(resolved != nil) path=\(resolved ?? "-")")
                i += 1
            }
        }
        sqlite3_finalize(stmt)

        // 6. How many hidden candidates actually exist on disk?
        if let stmt2 = prepare(db, "SELECT ZDIRECTORY, ZFILENAME FROM ZASSET WHERE ZHIDDEN = 1 AND ZFILENAME IS NOT NULL") {
            defer { sqlite3_finalize(stmt2) }
            var total = 0, hit = 0, miss = 0, cloudOnly = 0
            var sampleHit: [String] = []
            var sampleMiss: [String] = []
            while sqlite3_step(stmt2) == SQLITE_ROW {
                guard let dc = sqlite3_column_text(stmt2, 0), let fc = sqlite3_column_text(stmt2, 1) else { continue }
                let dir = String(cString: dc), file = String(cString: fc)
                total += 1
                let candidates = resolvedCandidates(dir: dir, file: file)
                if let found = candidates.first(where: { bool(hd_status($0)["exists"]) }) {
                    hit += 1
                    if sampleHit.count < 5 { sampleHit.append(found) }
                } else {
                    miss += 1
                    if dir.hasPrefix("PhotoData/CPLAssets") { cloudOnly += 1 }
                    if sampleMiss.count < 5 { sampleMiss.append("\(dir)/\(file)") }
                }
            }
            lines.append("   隐藏候选路径: 共 \(total)，命中 \(hit)，缺失 \(miss)（其中 CPLAssets 缺失 \(cloudOnly)）")
            if !sampleHit.isEmpty { lines.append("   命中样例: \(sampleHit.joined(separator: " | "))") }
            if !sampleMiss.isEmpty { lines.append("   缺失样例: \(sampleMiss.joined(separator: " | "))") }
        }

        // 6b. Where do hidden assets live? Top grouped directories and local tree checks.
        if let stmt3 = prepare(db, "SELECT SUBSTR(ZDIRECTORY, 1, 24), COUNT(*) FROM ZASSET WHERE ZHIDDEN = 1 GROUP BY 1 ORDER BY 2 DESC LIMIT 5") {
            defer { sqlite3_finalize(stmt3) }
            var groups: [String] = []
            while sqlite3_step(stmt3) == SQLITE_ROW {
                let d = sqlite3_column_text(stmt3, 0).map { String(cString: $0) } ?? ""
                groups.append("\(d)=\(sqlite3_column_int(stmt3, 1))")
            }
            lines.append("   隐藏目录分布: \(groups.joined(separator: ", "))")
        }
        for (name, p) in [("DCIM", dcimRoot), ("CPLAssets", mediaRoot + "/PhotoData/CPLAssets")] {
            let s = dict(hd_status(p))
            lines.append("   本地 \(name) 存在=\(bool(s["exists"])) 可读=\(bool(s["readable"])) 可列=\(bool(s["listable"]))")
            if bool(s["listable"]), let r = hd_list(p) as? [String: Any],
               let entries = r["entries"] as? [[String: Any]] {
                lines.append("   \(name) 顶层条目: \(entries.prefix(6).map { string($0["name"]) ?? "?" }.joined(separator: ", "))（共 \(entries.count)）")
            }
        }

        // 6c. Lightweight CPLAssets/thumbnail spot check for one missing hidden item.
        if let stmt4 = prepare(db, "SELECT ZDIRECTORY, ZFILENAME FROM ZASSET WHERE ZHIDDEN = 1 AND ZFILENAME IS NOT NULL LIMIT 1") {
            defer { sqlite3_finalize(stmt4) }
            if sqlite3_step(stmt4) == SQLITE_ROW,
               let dc = sqlite3_column_text(stmt4, 0), let fc = sqlite3_column_text(stmt4, 1) {
                let dir = String(cString: dc), file = String(cString: fc)
                let fullDir = mediaRoot + "/" + dir
                let ds = dict(hd_status(fullDir))
                lines.append("   CPLAssets 抽查: \(fullDir) 存在=\(bool(ds["exists"])) 可读=\(bool(ds["readable"])) 可列=\(bool(ds["listable"]))")
                let lr = dict(hd_list(fullDir))
                if let entries = lr["entries"] as? [[String: Any]], bool(lr["ok"]) {
                    lines.append("      目录条目数=\(entries.count) 样例: \(entries.prefix(6).map { string($0["name"]) ?? "?" }.joined(separator: ", "))")
                } else {
                    lines.append("      目录列举失败 errno=\((lr["errnoValue"] as? NSNumber)?.intValue ?? -1)")
                }
                let sameGroup = (file as NSString).deletingPathExtension
                let idName = (sameGroup as NSString).lastPathComponent
                lines.append("      目标文件=\(file) 本地存在=\(bool(hd_status(fullDir + "/" + file)["exists"]))")
            }
        }
        for (name, p) in [("PhotoData", mediaRoot + "/PhotoData"),
                          ("Thumbnails", mediaRoot + "/PhotoData/Thumbnails"),
                          ("CPL", mediaRoot + "/PhotoData/CPL"),
                          ("Render", mediaRoot + "/PhotoData/Render")]
        {
            let s = dict(hd_status(p))
            if bool(s["exists"]) {
                var extra = ""
                if bool(s["listable"]), let r = hd_list(p) as? [String: Any],
                   let entries = r["entries"] as? [[String: Any]] {
                    extra = " 顶层=\(entries.prefix(5).map { string($0["name"]) ?? "?" }.joined(separator: ", "))（共 \(entries.count)）"
                }
                lines.append("   缓存 \(name)：存在=true 可读=\(bool(s["readable"])) 可列=\(bool(s["listable"]))\(extra)")
            } else {
                lines.append("   缓存 \(name)：存在=false")
            }
        }

        // 7. Hidden album membership, for cross-checking.
        let albumTotal = hasVis ? scalarInt(db, "SELECT COUNT(*) FROM ZASSET WHERE ZVISIBILITYSTATE = 1") : -1
        lines.append("   ZVISIBILITYSTATE=1 计数=\(albumTotal)")
        let albums = tableColumns(db, "ZGENERICALBUM")
        lines.append("   ZGENERICALBUM 列: \(albums.prefix(12).joined(separator: ", "))")
        lines.append("   Hidden 相册: \(scalarInt(db, "SELECT COUNT(*) FROM ZGENERICALBUM WHERE ZTITLE LIKE '%Hidden%' OR ZTITLE LIKE '%隐藏%'")) 个")

        return lines
    }

    private static func scalarInt(_ db: OpaquePointer, _ sql: String) -> Int {
        guard let stmt = prepare(db, sql) else { return -1 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    private static func tableColumns(_ db: OpaquePointer, _ table: String) -> [String] {
        guard let stmt = prepare(db, "PRAGMA table_info(\(table))") else { return [] }
        defer { sqlite3_finalize(stmt) }
        var cols: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) { cols.append(String(cString: c)) }
        }
        return cols
    }

    /// Copies Photos.sqlite (+ WAL/SHM) into Caches/PhotosDB and returns its URL.
    private static func preparePhotosDatabase() -> URL? {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dbDir = caches.appendingPathComponent("PhotosDB", isDirectory: true)
        try? fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = dbDir.appendingPathComponent("Photos.sqlite")
        var ok = false
        for suffix in ["", "-wal", "-shm"] {
            let src = photosDatabase + suffix
            let dst = dbURL.path + suffix
            try? fm.removeItem(atPath: dst)
            guard bool(hd_status(src)["exists"]) else { continue }
            if copyMediaFile(src, to: dst) { ok = true }
        }
        return ok ? dbURL : nil
    }

    private static func openDatabase(_ url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        return db
    }


    // MARK: - Photo listing

    /// Default cap for the list. Scanning all of Media walks the derivative cache
    /// (PhotoData/UBF/...) first, so we stay bounded and scan DCIM originals only.
    static let photoLimit = 2000
    static let dcimRoot = "/private/var/mobile/Media/DCIM"
    static let photosDatabase = "/private/var/mobile/Media/PhotoData/Photos.sqlite"

    /// Lists photo/video items capped at `limit`.
    /// Priority: hidden originals → hidden derivatives → normal originals →
    /// normal derivatives → other cached thumbnails.
    static func listPhotos(limit: Int = photoLimit) -> [Hotd0gPhoto] {
        let sources = collectPhotoSources()
        var out: [Hotd0gPhoto] = []
        var seen = Set<String>()

        func append(_ paths: [String], hidden: Bool, derivative: Bool) {
            for p in paths {
                guard out.count < limit else { return }
                let key = derivative ? p : "orig:" + p
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                let name = (p as NSString).lastPathComponent
                out.append(Hotd0gPhoto(path: p,
                                       originalPath: derivative ? nil : p,
                                       assetName: name,
                                       isVideo: derivative ? false : isVideoPath(p),
                                       isHidden: hidden,
                                       isDerivative: derivative))
            }
        }

        func appendRows(_ rows: [(original: String, thumb: String?)], hidden: Bool) {
            for row in rows {
                guard out.count < limit else { return }
                let hasOriginal = bool(hd_status(row.original)["exists"])
                let display = row.thumb ?? row.original
                let key = row.thumb == nil ? "orig:" + row.original : "thumb:" + row.thumb!
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                out.append(Hotd0gPhoto(path: display,
                                       originalPath: hasOriginal ? row.original : nil,
                                       assetName: (row.original as NSString).lastPathComponent,
                                       isVideo: hasOriginal && isVideoPath(row.original),
                                       isHidden: hidden,
                                       isDerivative: row.thumb != nil && !hasOriginal))
            }
        }

        // 1. Hidden originals that exist locally (with their own thumbnail when available).
        appendRows(sources.hiddenOriginals, hidden: true)
        // 2. Hidden derivatives (original not downloaded).
        appendRows(sources.hiddenDerivatives, hidden: true)
        // 3. Normal originals that exist locally.
        appendRows(sources.normalOriginals, hidden: false)
        // 4. Normal derivatives (original not downloaded).
        appendRows(sources.normalDerivatives, hidden: false)
        // 5. Other cached thumbnails not tied to a listed asset.
        append(sources.otherDerivatives, hidden: false, derivative: true)
        return out
    }

    private struct SourceRow {
        /// Original path (may not exist locally for derivative rows).
        let original: String
        /// Thumbnail path, when one exists.
        let thumb: String?
    }

    private struct PhotoSources {
        var hiddenOriginals: [SourceRow] = []
        var hiddenDerivatives: [SourceRow] = []
        var normalOriginals: [SourceRow] = []
        var normalDerivatives: [SourceRow] = []
        var otherDerivatives: [String] = []
        var derivativeIndexCount: Int = 0
    }

    private struct AssetRow {
        let dir: String
        let file: String
        let hidden: Bool
    }

    /// Splits all assets into originals that exist locally and derivatives for rows
    /// whose original is not downloaded.
    private static func collectPhotoSources() -> PhotoSources {
        var result = PhotoSources()
        let rows = loadAssetRows()
        let hidden = rows.filter { $0.hidden }
        let normal = rows.filter { !$0.hidden }

        // Build the thumbnail index once; it maps asset UUID -> thumbnail file.
        let index = derivativeIndex()
        result.derivativeIndexCount = index.count
        var usedThumbs = Set<String>()

        func makeRows(_ rows: [AssetRow], hidden: Bool) -> (originals: [SourceRow], derivatives: [SourceRow]) {
            var originals: [SourceRow] = []
            var derivatives: [SourceRow] = []
            for row in rows {
                let candidates = resolvedCandidates(dir: row.dir, file: row.file)
                let original = candidates.first(where: { bool(hd_status($0)["exists"]) })
                    ?? candidates.first ?? ""
                let key = assetUUID(row.file)
                let thumb = index[key]
                if let thumb { usedThumbs.insert(thumb) }
                if original.isEmpty { continue }
                if bool(hd_status(original)["exists"]) {
                    originals.append(SourceRow(original: original, thumb: thumb))
                } else {
                    if let thumb {
                        derivatives.append(SourceRow(original: original, thumb: thumb))
                    }
                }
            }
            return (originals, derivatives)
        }

        let h = makeRows(hidden, hidden: true)
        result.hiddenOriginals = h.originals
        result.hiddenDerivatives = h.derivatives
        let n = makeRows(normal, hidden: false)
        result.normalOriginals = n.originals
        result.normalDerivatives = n.derivatives

        // Any thumbnail in the index that was not paired with a DB asset.
        for (_, p) in index where !usedThumbs.contains(p) {
            result.otherDerivatives.append(p)
        }
        result.otherDerivatives.sort()
        return result
    }

    private static func loadAssetRows() -> [AssetRow] {
        guard let dbURL = preparePhotosDatabase() else { return [] }
        guard let db = openDatabase(dbURL) else {
            try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            return []
        }
        defer {
            sqlite3_close(db)
            try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
        }
        let sql = "SELECT ZDIRECTORY, ZFILENAME, ZHIDDEN FROM ZASSET WHERE ZFILENAME IS NOT NULL"
        guard let stmt = prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [AssetRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let dirC = sqlite3_column_text(stmt, 0), let fileC = sqlite3_column_text(stmt, 1) else { continue }
            rows.append(AssetRow(dir: String(cString: dirC),
                                 file: String(cString: fileC),
                                 hidden: sqlite3_column_int(stmt, 2) == 1))
        }
        return rows
    }

    /// Asset UUID normalized to 32 uppercase hex characters.
    private static func assetUUID(_ fileName: String) -> String {
        ((fileName as NSString).deletingPathExtension)
            .uppercased().replacingOccurrences(of: "-", with: "")
    }

    /// Map normalized asset UUID -> local thumbnail/derivative path.
    /// V2 stores thumbnails inside per-asset folders named after the asset
    /// (e.g. V2/PhotoData/CPLAssets/groupN/<UUID>.HEIC/<n>.JPG), so a UUID may
    /// come from either a directory name or a file name.
    private static func derivativeIndex() -> [String: String] {
        var index: [String: String] = [:]
        var stack = [mediaRoot + "/PhotoData/Thumbnails/V2"]
        var visited = 0
        let maxVisited = 100000
        while let dir = stack.popLast(), visited < maxVisited {
            guard let r = hd_list(dir) as? [String: Any], bool(r["ok"]) else { continue }
            let entries = r["entries"] as? [[String: Any]] ?? []
            for e in entries {
                visited += 1
                if visited >= maxVisited { break }
                let name = string(e["name"]) ?? ""
                let full = dir + "/" + name
                if bool(e["isDir"]) {
                    if let key = uuidKey(from: name), index[key] == nil {
                        index[key] = firstPreviewFile(in: full)
                    }
                    stack.append(full)
                } else if bool(e["isLink"]) {
                    continue
                } else if isPreviewImage(name), let key = uuidKey(from: name), index[key] == nil {
                    index[key] = full
                }
            }
        }
        return index
    }

    /// Returns the path of the first image (or any file) inside a per-asset folder.
    private static func firstPreviewFile(in dir: String) -> String? {
        guard let r = hd_list(dir) as? [String: Any], bool(r["ok"]),
              let entries = r["entries"] as? [[String: Any]] else { return nil }
        for e in entries {
            let name = string(e["name"]) ?? ""
            if bool(e["isDir"]) { continue }
            if isPreviewImage(name) { return dir + "/" + name }
        }
        if let first = entries.first(where: { !bool($0["isDir"]) }),
           let name = string(first["name"]) {
            return dir + "/" + name
        }
        // Some layouts nest one more level: per-asset folder/<variant>/file.jpg
        for e in entries where bool(e["isDir"]) {
            if let sub = string(e["name"]) {
                if let p = firstPreviewFile(in: dir + "/" + sub) { return p }
            }
        }
        return nil
    }

    /// Extracts a 32-hex UUID from a file name (hyphens ignored).
    private static func uuidKey(from name: String) -> String? {
        let base = (name as NSString).deletingPathExtension
            .uppercased().replacingOccurrences(of: "-", with: "")
        let chars = Array(base)
        guard chars.count >= 32 else { return nil }
        for start in 0...(chars.count - 32) {
            let slice = chars[start..<(start + 32)]
            if slice.allSatisfy({ $0.isHexDigit }) {
                return String(slice)
            }
        }
        return nil
    }

    private static func isPreviewImage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "heif", "webp", "bmp", "gif", "tif", "tiff"].contains(ext)
    }

    /// Candidate full paths for a ZASSET row. `ZDIRECTORY` is relative to `Media`:
    /// values already prefixed with `PhotoData/` or `DCIM/` are appended directly to
    /// the Media root; short names (e.g. "100APPLE") are relative to DCIM.
    private static func resolvedCandidates(dir: String, file: String) -> [String] {
        let trimmed = dir.hasPrefix("/") ? String(dir.dropFirst()) : dir
        if trimmed.hasPrefix("PhotoData/") || trimmed.hasPrefix("DCIM/")
            || trimmed == "PhotoData" || trimmed == "DCIM" {
            return [mediaRoot + "/" + trimmed + "/" + file]
        }
        return [dcimRoot + "/" + trimmed + "/" + file]
    }

    /// Copies a Media file into the app sandbox in 4 MB chunks through hd_read.
    private static func copyMediaFile(_ src: String, to dst: String) -> Bool {
        let chunk: UInt64 = 4 * 1024 * 1024
        var offset: UInt64 = 0
        _ = FileManager.default.createFile(atPath: dst, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: dst)) else { return false }
        defer { try? handle.close() }
        while true {
            guard let r = dictOptional(hd_read(src, offset, chunk)), bool(r["ok"]),
                  let data = r["data"] as? Data else { return false }
            if data.isEmpty { break }
            do { try handle.write(contentsOf: data) } catch { return false }
            offset += UInt64(data.count)
            if data.count < Int(chunk) { break }
        }
        return true
    }

    static func isVideoPath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return !ext.isEmpty && videoExtensions.contains(ext)
    }

    private static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mkv", "3gp"
    ]

    /// Reads `maxBytes` at `offset` from a path the extension already covers.
    static func read(_ path: String, offset: UInt64 = 0, maxBytes: UInt64 = 64 * 1024) -> Data? {
        let r = dictOptional(hd_read(path, offset, maxBytes)) ?? [:]
        guard bool(r["ok"]) else { return nil }
        return r["data"] as? Data
    }

    /// Reads a small thumbnail file on demand for the list row.
    static func thumbnailData(_ path: String) -> Data? {
        let r = dictOptional(hd_read(path, 0, 4 * 1024 * 1024)) ?? [:]
        guard bool(r["ok"]) else { return nil }
        return r["data"] as? Data
    }

    /// True when the asset's original file is present locally.
    static func hasOriginal(_ photo: Hotd0gPhoto) -> Bool {
        guard let p = photo.originalPath, !p.isEmpty else { return false }
        return bool(hd_status(p)["exists"])
    }

    /// True when the path has an image extension that the list can preview.
    static func isPreviewImagePath(_ path: String) -> Bool {
        isPreviewImage((path as NSString).lastPathComponent)
    }

    /// Copies a file outside the sandbox into the app's Documents/ImportedPhotos
    /// directory by reading it in 4 MB chunks through the shim.
    @discardableResult
    static func copyToAppDocuments(_ path: String) -> String? {        let fm = FileManager.default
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
