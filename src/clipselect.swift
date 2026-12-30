import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import ImageIO
import SQLite3

private let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let isZH: Bool = {
    let pref = (ProcessInfo.processInfo.environment["clipselect_language"] ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    if pref == "zh" || pref == "zh-cn" || pref == "zh-hans" { return true }
    if pref == "en" { return false }
    return (Locale.preferredLanguages.first?.lowercased().hasPrefix("zh")) ?? false
}()

private func tr(_ zh: String, _ en: String) -> String {
    isZH ? zh : en
}

private let kindNames: [Int: String] = [
    0: tr("文字", "Text"),
    1: tr("图片", "Image"),
    2: tr("文件", "File")
]
private let kindSearchTerms: [Int: [String]] = [
    0: ["文字", "text"],
    1: ["图片", "image", "img"],
    2: ["文件", "file"]
]
private let rasterImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "tif", "tiff", "bmp"]
private let previewImageExtensions: Set<String> = rasterImageExtensions.union(["gif"])

private let imageDimsRegex = try! NSRegularExpression(pattern: "(\\d+)\\s*x\\s*(\\d+)", options: .caseInsensitive)
private let imageSizeRegex = try! NSRegularExpression(pattern: "\\(([^)]+)\\)")
private let categoryFilterRegex = try! NSRegularExpression(
    pattern: "^[:：](文字|图片|文件|text|image|img|file)(?:\\s+|$)",
    options: .caseInsensitive
)

private struct UndoBatchMeta: Codable {
    let id: String
    let count: Int
    let isClearAll: Bool
}

private struct SessionState: Codable {
    var session: String
    var selected: [String]
    var confirmClear: Bool
    var undoBatches: [UndoBatchMeta]
}

private struct UndoRow: Codable {
    let rowid: Int64
    let item: String
    let ts: Int64
    let app: String?
    let apppath: String?
    let dataType: Int
    let dataHash: String?
}

private struct ClipRow {
    let rowid: Int64
    let stamp: String
    let key: String
    let clip: String
    let kind: Int
    let token: String?
    let source: String
}

private struct CountSummary {
    let total: Int
    let text: Int
    let image: Int
    let file: Int

    var breakdown: String {
        var parts: [String] = []
        if text > 0 { parts.append(tr("\(text) 条文字", "\(text) text")) }
        if image > 0 { parts.append(tr("\(image) 张图片", "\(image) \(image == 1 ? "image" : "images")")) }
        if file > 0 { parts.append(tr("\(file) 条文件", "\(file) \(file == 1 ? "file" : "files")")) }
        return parts.joined(separator: " · ")
    }
}

private struct EntryView {
    let title: String
    let label: String
    let iconKind: String
    let detail: String
    let names: [String]
    let paths: [String]
    let iconPath: String?
    let iconIsFileIcon: Bool
    let quicklookURL: String?
    let unavailable: Bool
    let missing: Int
}

private struct IconSpec {
    let id: String
    let kind: String
    let path: String?
    let order: Int
    let picking: Bool
    let disabled: Bool
}

private enum ClipError: Error {
    case missingDatabase
    case message(String)
}

// MARK: - Paths & Environment

private let fm = FileManager.default

private func env(_ name: String) -> String {
    ProcessInfo.processInfo.environment[name] ?? ""
}

private func databasePath() -> String {
    let override = env("clipselect_db_path")
    if !override.isEmpty { return override }
    return NSHomeDirectory() + "/Library/Application Support/Alfred/Databases/clipboard.alfdb"
}

private func mediaDirPath() -> String {
    databasePath() + ".data"
}

private func isValidToken(_ token: String?) -> Bool {
    guard let token = token, !token.isEmpty else { return false }
    return token.range(of: "^[0-9a-fA-F]+\\.[a-zA-Z0-9]+$", options: .regularExpression) != nil
}

private func mediaPath(_ token: String?) -> String? {
    guard let token = token, isValidToken(token) else { return nil }
    return mediaDirPath() + "/" + token
}

private func cacheDir() throws -> String {
    let cache = env("alfred_workflow_cache")
    guard !cache.isEmpty else { throw ClipError.message(tr("Alfred 缓存目录不可用。", "Alfred workflow cache directory is unavailable.")) }
    try fm.createDirectory(atPath: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return cache
}

private func statePath() throws -> String {
    try cacheDir() + "/selection.json"
}

private func heartbeatPath() throws -> String {
    try cacheDir() + "/session.heartbeat"
}

private func undoRootDir() throws -> String {
    try cacheDir() + "/undo"
}

private func sessionUndoDir(_ session: String) throws -> String {
    try undoRootDir() + "/" + session
}

private func undoFlagPath(_ session: String) throws -> String {
    try sessionUndoDir(session) + "/has_undo"
}

private func intentPath() throws -> String {
    try cacheDir() + "/key.intent"
}

private func consumeFreshIntent(expectedSession: String) -> String? {
    guard let path = try? intentPath(),
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        return nil
    }
    try? fm.removeItem(atPath: path)
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let session = obj["session"] as? String,
          session == expectedSession,
          let action = obj["action"] as? String,
          let ts = obj["ts"] as? Double,
          Date().timeIntervalSince1970 - ts < 0.6 else {
        return nil
    }
    return action
}

private func iconCacheDir() throws -> String {
    let dir = try cacheDir() + "/icons-v3"
    if !fm.fileExists(atPath: dir) {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return dir
}

private func pasteStagingRootDir() throws -> String {
    try cacheDir() + "/paste-staging"
}

private func pastePlanDir() throws -> String {
    let dir = try cacheDir() + "/paste-plans"
    if !fm.fileExists(atPath: dir) {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return dir
}

private func pruneExpiredPastePlans(maxAge: TimeInterval = 60) {
    guard let root = try? pastePlanDir(),
          let entries = try? fm.contentsOfDirectory(atPath: root) else {
        return
    }
    let now = Date()
    for name in entries {
        let full = root + "/" + name
        if let attrs = try? fm.attributesOfItem(atPath: full),
           let mod = attrs[.modificationDate] as? Date,
           now.timeIntervalSince(mod) > maxAge {
            try? fm.removeItem(atPath: full)
        }
    }
}

private func pruneExpiredPasteStaging(maxAge: TimeInterval = 900) {
    guard let root = try? pasteStagingRootDir(),
          let entries = try? fm.contentsOfDirectory(atPath: root) else {
        return
    }
    let now = Date()
    for name in entries {
        let full = root + "/" + name
        if let attrs = try? fm.attributesOfItem(atPath: full),
           let mod = attrs[.modificationDate] as? Date,
           now.timeIntervalSince(mod) > maxAge {
            try? fm.removeItem(atPath: full)
        }
    }
}

private func isValidKey(_ key: String) -> Bool {
    key.range(of: "^[0-9]+:[0-9]+$", options: .regularExpression) != nil
}

private func parseKey(_ key: String) -> (rowid: Int64, ts: Int64)? {
    guard isValidKey(key) else { return nil }
    let parts = key.split(separator: ":")
    guard parts.count == 2, let id = Int64(parts[0]), let ts = Int64(parts[1]) else { return nil }
    return (id, ts)
}

// MARK: - State Persistence

private func saveState(_ state: SessionState) throws {
    let path = try statePath()
    let data = try JSONEncoder().encode(state)
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    try syncUndoFlag(state)
}

private func loadActiveState() throws -> SessionState {
    let path = try statePath()
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let state = try JSONDecoder().decode(SessionState.self, from: data)
    let expected = env("clipSession")
    if !expected.isEmpty && state.session != expected {
        throw ClipError.message(tr("选择会话已过期。", "Selection session expired."))
    }
    return state
}

private func touchHeartbeat(_ session: String) {
    guard let path = try? heartbeatPath() else { return }
    try? Data(session.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
}

private func syncUndoFlag(_ state: SessionState) throws {
    let dir = try sessionUndoDir(state.session)
    let flag = try undoFlagPath(state.session)
    if state.undoBatches.isEmpty {
        try? fm.removeItem(atPath: flag)
    } else {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("1".utf8).write(to: URL(fileURLWithPath: flag), options: .atomic)
    }
}

private func removeDirectoryIfExists(_ path: String) {
    if fm.fileExists(atPath: path) {
        try? fm.removeItem(atPath: path)
    }
}

// MARK: - SQLite Engine

private final class ClipDB {
    private var db: OpaquePointer?

    init(readOnly: Bool) throws {
        let path = databasePath()
        guard fm.fileExists(atPath: path) else {
            throw ClipError.missingDatabase
        }
        let flags = readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            if let handle = handle { sqlite3_close(handle) }
            throw ClipError.message(tr("无法读取 Alfred 剪贴板历史。", "Unable to read Alfred Clipboard History."))
        }
        sqlite3_busy_timeout(opened, 5000)
        self.db = opened
    }

    deinit {
        if let db = db { sqlite3_close(db) }
    }

    private func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cstr)
    }

    func countSummary() -> CountSummary {
        let sql = "SELECT dataType, COUNT(*) FROM clipboard WHERE dataType IN (0,1,2) AND length(item) > 0 GROUP BY dataType"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return CountSummary(total: 0, text: 0, image: 0, file: 0)
        }
        defer { sqlite3_finalize(stmt) }
        var text = 0, image = 0, file = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = Int(sqlite3_column_int(stmt, 0))
            let count = Int(sqlite3_column_int(stmt, 1))
            switch kind {
            case 0: text = count
            case 1: image = count
            case 2: file = count
            default: break
            }
        }
        return CountSummary(total: text + image + file, text: text, image: image, file: file)
    }

    func queryEntries(categoryKind: Int?, term: String, limit: Int?) -> [ClipRow] {
        var clauses = ["dataType IN (0,1,2)", "length(item) > 0"]
        if let kind = categoryKind {
            if kind == 1 {
                clauses.append("dataType IN (1,2)")
            } else {
                clauses.append("dataType = \(kind)")
            }
        }
        if !term.isEmpty {
            clauses.append("(dataType != 0 OR instr(lower(CAST(item AS TEXT)), ?) > 0)")
        }
        var sql = "SELECT rowid, CAST(ts AS TEXT), CAST(item AS TEXT), dataType, dataHash, COALESCE(app, '') FROM clipboard WHERE "
            + clauses.joined(separator: " AND ")
            + " ORDER BY ts DESC, rowid DESC"
        if let limit = limit {
            sql += " LIMIT \(limit)"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if !term.isEmpty {
            sqlite3_bind_text(stmt, 1, term, -1, sqliteTransient)
        }
        var rows: [ClipRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(stmt, 0)
            let stamp = columnString(stmt, 1) ?? "0"
            let clip = columnString(stmt, 2) ?? ""
            let kind = Int(sqlite3_column_int(stmt, 3))
            let token = columnString(stmt, 4)
            let source = columnString(stmt, 5) ?? ""
            rows.append(ClipRow(rowid: rowid, stamp: stamp, key: "\(rowid):\(stamp)", clip: clip, kind: kind, token: token, source: source))
        }
        return rows
    }

    func findEntries(keys: [String]) -> [ClipRow] {
        let parsed = keys.compactMap(parseKey)
        guard !parsed.isEmpty else { return [] }
        let ids = Array(Set(parsed.map { String($0.rowid) })).joined(separator: ",")
        let sql = "SELECT rowid, CAST(ts AS TEXT), CAST(item AS TEXT), dataType, dataHash, COALESCE(app, '') FROM clipboard WHERE dataType IN (0,1,2) AND length(item) > 0 AND rowid IN (\(ids))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var byKey: [String: ClipRow] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(stmt, 0)
            let stamp = columnString(stmt, 1) ?? "0"
            let clip = columnString(stmt, 2) ?? ""
            let kind = Int(sqlite3_column_int(stmt, 3))
            let token = columnString(stmt, 4)
            let source = columnString(stmt, 5) ?? ""
            let key = "\(rowid):\(stamp)"
            byKey[key] = ClipRow(rowid: rowid, stamp: stamp, key: key, clip: clip, kind: kind, token: token, source: source)
        }
        return keys.compactMap { byKey[$0] }
    }

    func fetchUndoRows(keys: [String]?) -> [UndoRow] {
        let sql: String
        if let keys = keys {
            let parsed = keys.compactMap(parseKey)
            guard !parsed.isEmpty else { return [] }
            let conds = parsed.map { "(rowid = \($0.rowid) AND CAST(ts AS TEXT) = '\($0.ts)')" }.joined(separator: " OR ")
            sql = "SELECT rowid, CAST(item AS TEXT), CAST(ts AS INTEGER), app, apppath, dataType, dataHash FROM clipboard WHERE \(conds)"
        } else {
            sql = "SELECT rowid, CAST(item AS TEXT), CAST(ts AS INTEGER), app, apppath, dataType, dataHash FROM clipboard"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [UndoRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(UndoRow(
                rowid: sqlite3_column_int64(stmt, 0),
                item: columnString(stmt, 1) ?? "",
                ts: sqlite3_column_int64(stmt, 2),
                app: columnString(stmt, 3),
                apppath: columnString(stmt, 4),
                dataType: Int(sqlite3_column_int(stmt, 5)),
                dataHash: columnString(stmt, 6)
            ))
        }
        return rows
    }

    func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if let errMsg = errMsg { sqlite3_free(errMsg) }
        guard rc == SQLITE_OK else {
            throw ClipError.message(tr("更新剪贴板数据库失败。", "Failed to update clipboard database."))
        }
    }

    func deleteRows(keys: [String]?) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            if let keys = keys {
                let parsed = keys.compactMap(parseKey)
                guard !parsed.isEmpty else {
                    try? exec("ROLLBACK;")
                    return
                }
                let conds = parsed.map { "(rowid = \($0.rowid) AND CAST(ts AS TEXT) = '\($0.ts)')" }.joined(separator: " OR ")
                try exec("DELETE FROM clipboard WHERE \(conds);")
            } else {
                try exec("DELETE FROM clipboard;")
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    func usedTokens(among tokens: [String]) -> Set<String> {
        let valid = Array(Set(tokens.filter { isValidToken($0) }))
        guard !valid.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: valid.count).joined(separator: ",")
        let sql = "SELECT DISTINCT dataHash FROM clipboard WHERE dataHash IN (\(placeholders))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, token) in valid.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), token, -1, sqliteTransient)
        }
        var used: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let token = columnString(stmt, 0) { used.insert(token) }
        }
        return used
    }

    func restoreRows(_ rows: [UndoRow]) throws {
        guard !rows.isEmpty else { return }
        try exec("BEGIN IMMEDIATE;")
        do {
            let sqlWithID = "INSERT OR IGNORE INTO clipboard(rowid, item, ts, app, apppath, dataType, dataHash) VALUES (?, ?, ?, ?, ?, ?, ?)"
            let sqlNoID = "INSERT INTO clipboard(item, ts, app, apppath, dataType, dataHash) VALUES (?, ?, ?, ?, ?, ?)"
            var stmtID: OpaquePointer?
            var stmtNoID: OpaquePointer?
            guard sqlite3_prepare_v2(db, sqlWithID, -1, &stmtID, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, sqlNoID, -1, &stmtNoID, nil) == SQLITE_OK else {
                if let s = stmtID { sqlite3_finalize(s) }
                if let s = stmtNoID { sqlite3_finalize(s) }
                throw ClipError.message(tr("恢复剪贴板记录失败。", "Failed to restore clipboard history."))
            }
            defer {
                sqlite3_finalize(stmtID)
                sqlite3_finalize(stmtNoID)
            }

            func bindOptional(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
                if let value = value {
                    sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
                } else {
                    sqlite3_bind_null(stmt, idx)
                }
            }

            for row in rows {
                sqlite3_reset(stmtID)
                sqlite3_clear_bindings(stmtID)
                sqlite3_bind_int64(stmtID, 1, row.rowid)
                sqlite3_bind_text(stmtID, 2, row.item, -1, sqliteTransient)
                sqlite3_bind_int64(stmtID, 3, row.ts)
                bindOptional(stmtID, 4, row.app)
                bindOptional(stmtID, 5, row.apppath)
                sqlite3_bind_int(stmtID, 6, Int32(row.dataType))
                bindOptional(stmtID, 7, row.dataHash)
                guard sqlite3_step(stmtID) == SQLITE_DONE else {
                    throw ClipError.message(tr("恢复剪贴板记录失败。", "Failed to restore clipboard history."))
                }
                if sqlite3_changes(db) == 0 {
                    sqlite3_reset(stmtNoID)
                    sqlite3_clear_bindings(stmtNoID)
                    sqlite3_bind_text(stmtNoID, 1, row.item, -1, sqliteTransient)
                    sqlite3_bind_int64(stmtNoID, 2, row.ts)
                    bindOptional(stmtNoID, 3, row.app)
                    bindOptional(stmtNoID, 4, row.apppath)
                    sqlite3_bind_int(stmtNoID, 5, Int32(row.dataType))
                    bindOptional(stmtNoID, 6, row.dataHash)
                    guard sqlite3_step(stmtNoID) == SQLITE_DONE else {
                        throw ClipError.message(tr("恢复剪贴板记录失败。", "Failed to restore clipboard history."))
                    }
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }
}

// MARK: - Formatting & Describing Entries

private func compactText(_ value: String, limit: Int = 82) -> String {
    let collapsed = value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if collapsed.count <= limit { return collapsed }
    return String(collapsed.prefix(limit - 1)) + "…"
}

private func relativeTime(_ stamp: String) -> String {
    let ts = Double(stamp) ?? 0
    let age = max(0, Date().timeIntervalSinceReferenceDate - ts)
    if age < 60 { return tr("刚刚", "Just now") }
    if age < 3600 { return tr("\(Int(age / 60)) 分钟前", "\(Int(age / 60))m ago") }
    if age < 86400 { return tr("\(Int(age / 3600)) 小时前", "\(Int(age / 3600))h ago") }
    return tr("\(Int(age / 86400)) 天前", "\(Int(age / 86400))d ago")
}

private func readFilePaths(_ plistPath: String?) -> [String] {
    guard let plistPath = plistPath,
          let arr = NSArray(contentsOfFile: plistPath) as? [String],
          arr.allSatisfy({ $0.hasPrefix("/") }) else {
        return []
    }
    return arr
}

private let decimalFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

private func isImageFilePath(_ path: String, includeAnimated: Bool = true) -> Bool {
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    let allowed = includeAnimated ? previewImageExtensions : rasterImageExtensions
    guard allowed.contains(ext) else { return false }
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let rv = try? resolved.resourceValues(forKeys: [.isDirectoryKey])
    return rv?.isDirectory != true
}

private func loadImagePasteData(at path: String) -> (png: Data, tiff: Data)? {
    guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
          !raw.isEmpty else {
        return nil
    }
    let isPNG = raw.count >= 8 && raw.prefix(8).elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let isTIFF = raw.count >= 4 && (
        raw.prefix(4).elementsEqual([0x49, 0x49, 0x2A, 0x00]) ||
        raw.prefix(4).elementsEqual([0x4D, 0x4D, 0x00, 0x2A])
    )

    func decodeBitmap(applyOrientation: Bool) -> NSBitmapImageRep? {
        if applyOrientation,
           let src = CGImageSourceCreateWithData(raw as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           orient > 1,
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           max(w, h) > 0,
           let rotated = CGImageSourceCreateThumbnailAtIndex(src, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: max(w, h)
           ] as CFDictionary) {
            return NSBitmapImageRep(cgImage: rotated)
        }
        if let rep = NSBitmapImageRep(data: raw) { return rep }
        guard let src = CGImageSourceCreateWithData(raw as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return NSBitmapImageRep(cgImage: cg)
    }

    guard let bitmap = decodeBitmap(applyOrientation: !isPNG && !isTIFF) else { return nil }
    if isPNG {
        guard let tiff = bitmap.tiffRepresentation else { return nil }
        return (png: raw, tiff: tiff)
    }
    if isTIFF {
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return (png: png, tiff: raw)
    }
    guard let png = bitmap.representation(using: .png, properties: [:]),
          let tiff = bitmap.tiffRepresentation else {
        return nil
    }
    return (png: png, tiff: tiff)
}

private func describeEntry(_ row: ClipRow) -> EntryView {
    if row.kind == 0 {
        let trimmed = row.clip.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLink = trimmed.range(of: "^https?://\\S+$", options: [.regularExpression, .caseInsensitive]) != nil
        let charCount = row.clip.count
        let countStr = decimalFormatter.string(from: NSNumber(value: charCount)) ?? "\(charCount)"
        let title = compactText(row.clip)
        return EntryView(
            title: title.isEmpty ? tr("空白文本", "Blank Text") : title,
            label: isLink ? tr("链接", "Link") : tr("文字", "Text"),
            iconKind: isLink ? "link" : "text",
            detail: tr("\(countStr) 字", "\(countStr) \(charCount == 1 ? "char" : "chars")"),
            names: [],
            paths: [],
            iconPath: nil,
            iconIsFileIcon: false,
            quicklookURL: nil,
            unavailable: false,
            missing: 0
        )
    }

    let path = mediaPath(row.token)
    if row.kind == 1 {
        let fullRange = NSRange(row.clip.startIndex..., in: row.clip)
        var title = tr("图片", "Image")
        if let match = imageDimsRegex.firstMatch(in: row.clip, range: fullRange),
           let r1 = Range(match.range(at: 1), in: row.clip),
           let r2 = Range(match.range(at: 2), in: row.clip) {
            title = tr("图片  \(row.clip[r1]) × \(row.clip[r2])", "Image  \(row.clip[r1]) × \(row.clip[r2])")
        }
        var detail = ""
        if let match = imageSizeRegex.firstMatch(in: row.clip, range: fullRange),
           let r1 = Range(match.range(at: 1), in: row.clip) {
            detail = String(row.clip[r1])
        }
        let exists = path.map { fm.fileExists(atPath: $0) } ?? false
        return EntryView(
            title: title,
            label: tr("图片", "Image"),
            iconKind: "image",
            detail: detail,
            names: [],
            paths: [],
            iconPath: exists ? path : nil,
            iconIsFileIcon: false,
            quicklookURL: exists ? path : nil,
            unavailable: !exists,
            missing: 0
        )
    }

    let paths = readFilePaths(path)
    let available = paths.filter { fm.fileExists(atPath: $0) }
    let names = paths.map { URL(fileURLWithPath: $0).lastPathComponent }
    let firstName = names.first ?? tr("文件", "File")
    let missing = paths.count - available.count
    let title = paths.count > 1
        ? compactText(firstName, limit: 64) + tr(" 等 \(paths.count) 项", " +\(paths.count - 1) more")
        : compactText(firstName)
    let singleImageFile: Bool = {
        guard paths.count == 1, let firstPath = paths.first else { return false }
        if available.first != nil {
            return isImageFilePath(firstPath, includeAnimated: true)
        }
        let ext = URL(fileURLWithPath: firstPath).pathExtension.lowercased()
        return previewImageExtensions.contains(ext)
    }()
    let detail: String
    if paths.count > 1 {
        detail = tr("\(paths.count) 项", "\(paths.count) items")
    } else if let firstPath = available.first {
        let resolvedURL = URL(fileURLWithPath: firstPath).resolvingSymlinksInPath()
        let rv = try? resolvedURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        if rv?.isDirectory == true && rv?.isPackage != true {
            detail = tr("文件夹", "Folder")
        } else {
            let ext = URL(fileURLWithPath: firstPath).pathExtension.uppercased()
            detail = (!ext.isEmpty && ext.count <= 10) ? ext : ""
        }
    } else {
        detail = ""
    }
    return EntryView(
        title: title,
        label: singleImageFile ? tr("图片", "Image") : tr("文件", "File"),
        iconKind: singleImageFile ? "image" : "file",
        detail: detail,
        names: names,
        paths: paths,
        iconPath: available.first,
        iconIsFileIcon: !singleImageFile && !available.isEmpty,
        quicklookURL: available.first,
        unavailable: paths.isEmpty || missing > 0,
        missing: missing
    )
}

// MARK: - In-Process Icon Renderer

private func srgbColor(_ hex: UInt32) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 255) / 255,
        green: CGFloat((hex >> 8) & 255) / 255,
        blue: CGFloat(hex & 255) / 255,
        alpha: 1
    )
}

private func symbolImage(for spec: IconSpec) -> (image: NSImage, isPreview: Bool)? {
    if spec.kind == "image", let path = spec.path,
       let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
       let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
       ] as CFDictionary) {
        return (NSImage(cgImage: image, size: .zero), true)
    }
    if spec.kind == "file", let path = spec.path {
        return (NSWorkspace.shared.icon(forFile: path), true)
    }
    let symbolMap = [
        "text": "text.alignleft",
        "link": "link",
        "image": "photo.fill",
        "file": "doc.fill",
        "select": "checklist",
        "paste": "doc.on.clipboard",
        "empty": "magnifyingglass",
        "warning": "exclamationmark.triangle",
        "delete": "trash",
        "clear": "trash.fill",
        "cancel": "arrow.uturn.backward",
        "undo": "arrow.uturn.backward.circle"
    ]
    guard let symbol = NSImage(systemSymbolName: symbolMap[spec.kind] ?? "doc", accessibilityDescription: nil) else {
        return nil
    }
    let tint: NSColor
    switch spec.kind {
    case "text":
        tint = srgbColor(0x2563EB)
    case "link":
        tint = srgbColor(0x0D9488)
    case "image":
        tint = srgbColor(0x7C3AED)
    case "file":
        tint = srgbColor(0xD97706)
    case "delete", "clear":
        tint = srgbColor(0xC94A4A)
    case "undo":
        tint = srgbColor(0x2F6FB6)
    case "paste", "select":
        tint = srgbColor(0x287F78)
    default:
        tint = srgbColor(0x5C6C7C)
    }
    guard let configured = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 54, weight: .semibold))?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [tint])) else {
        return nil
    }
    return (configured, false)
}

private func drawCornerTypeBadge(symbolName: String, fillHex: UInt32, disabled: Bool) {
    let badgeRect = NSRect(x: 3, y: 87, width: 38, height: 38)
    let badge = NSBezierPath(ovalIn: badgeRect)
    srgbColor(fillHex).withAlphaComponent(disabled ? 0.5 : 1.0).setFill()
    badge.fill()
    NSColor.white.setStroke()
    badge.lineWidth = 3
    badge.stroke()

    guard let raw = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil),
          let glyph = raw.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold))?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white])),
          glyph.size.width > 0, glyph.size.height > 0 else {
        return
    }
    let maxSide: CGFloat = 20
    let scale = min(maxSide / glyph.size.width, maxSide / glyph.size.height)
    let w = glyph.size.width * scale
    let h = glyph.size.height * scale
    let target = NSRect(
        x: badgeRect.midX - w / 2,
        y: badgeRect.midY - h / 2,
        width: w,
        height: h
    )
    glyph.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
}

private func drawIcon(_ spec: IconSpec, to output: URL) throws {
    let size = NSSize(width: 128, height: 128)
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let bounds = NSRect(origin: .zero, size: size).insetBy(dx: 5, dy: 5)
    let tile = NSBezierPath(roundedRect: bounds, xRadius: 24, yRadius: 24)
    let resolved = symbolImage(for: spec)
    let hasPreview = (resolved?.isPreview == true)

    let tileBg: UInt32
    let strokeHex: UInt32
    let strokeWidth: CGFloat
    switch spec.kind {
    case "text":
        tileBg = 0xE7F0FF
        strokeHex = 0x9BBDF9
        strokeWidth = 2
    case "link":
        tileBg = 0xE2F7F4
        strokeHex = 0x6FD6C8
        strokeWidth = 2
    case "image":
        tileBg = hasPreview ? 0xF3F4F7 : 0xF3ECFF
        strokeHex = hasPreview ? 0xB898F6 : 0xC4B0F8
        strokeWidth = 2
    case "file":
        tileBg = hasPreview ? 0xF7F4EE : 0xFEF4DD
        strokeHex = hasPreview ? 0xEAB96C : 0xF0C268
        strokeWidth = 2
    case "delete", "clear":
        tileBg = 0xF7EAEA
        strokeHex = 0xE7CACA
        strokeWidth = 1.5
    case "undo":
        tileBg = 0xEAF1FA
        strokeHex = 0xCADBF0
        strokeWidth = 1.5
    default:
        tileBg = 0xE7ECF1
        strokeHex = 0xD5DDE5
        strokeWidth = 1.5
    }
    srgbColor(tileBg).setFill()
    tile.fill()
    srgbColor(strokeHex).withAlphaComponent(0.9).setStroke()
    tile.lineWidth = strokeWidth
    tile.stroke()

    if let image = resolved?.image, image.size.width > 0, image.size.height > 0 {
        let inset: CGFloat
        if hasPreview && spec.kind == "image" {
            inset = 10
        } else if hasPreview && spec.kind == "file" {
            inset = 18
        } else {
            inset = 30
        }
        let frame = bounds.insetBy(dx: inset, dy: inset)
        let scale = min(frame.width / image.size.width, frame.height / image.size.height)
        let targetSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let target = NSRect(
            x: frame.midX - targetSize.width / 2,
            y: frame.midY - targetSize.height / 2,
            width: targetSize.width,
            height: targetSize.height
        )
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(
            roundedRect: frame,
            xRadius: (hasPreview && spec.kind == "image") ? 10 : 0,
            yRadius: (hasPreview && spec.kind == "image") ? 10 : 0
        ).addClip()
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: spec.disabled ? 0.45 : 1.0)
        NSGraphicsContext.restoreGraphicsState()

        if hasPreview && spec.kind == "image" {
            let photoBorder = NSBezierPath(roundedRect: target.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            NSColor.black.withAlphaComponent(0.10).setStroke()
            photoBorder.lineWidth = 1
            photoBorder.stroke()
        }
    }

    if hasPreview && spec.kind == "image" {
        drawCornerTypeBadge(symbolName: "photo.fill", fillHex: 0x7C3AED, disabled: spec.disabled)
    } else if hasPreview && spec.kind == "file" {
        drawCornerTypeBadge(symbolName: "doc.fill", fillHex: 0xD97706, disabled: spec.disabled)
    }

    if spec.picking {
        let badge = NSBezierPath(ovalIn: NSRect(x: 85, y: 1, width: 40, height: 40))
        srgbColor(spec.order > 0 ? 0x287F78 : 0xF7F9FB).setFill()
        badge.fill()
        srgbColor(spec.order > 0 ? 0xFFFFFF : 0xA3AFBB).setStroke()
        badge.lineWidth = 3
        badge.stroke()
        if spec.order > 0 {
            let text = String(spec.order) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 23, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            let extent = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: 105 - extent.width / 2, y: 21 - extent.height / 2), withAttributes: attrs)
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    if let png = bitmap.representation(using: .png, properties: [:]) {
        try png.write(to: output, options: .atomic)
    }
}

private func renderIconPath(for spec: IconSpec, cacheDir: String) -> String? {
    let signature = [spec.kind, spec.path ?? "", String(spec.order), String(spec.picking), String(spec.disabled)].joined(separator: "\n")
    let digest = SHA256.hash(data: Data(signature.utf8))
    let hash = digest.map { String(format: "%02x", $0) }.joined()
    let path = cacheDir + "/" + hash + ".png"
    if access(path, F_OK) == 0 { return path }
    do {
        try drawIcon(spec, to: URL(fileURLWithPath: path))
        return access(path, F_OK) == 0 ? path : nil
    } catch {
        return nil
    }
}

// MARK: - Helper Spawning & Session Start

private func executableDirectory() -> String {
    URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent().path
}

private func launchSpaceHelper(session: String) {
    guard env("clipselect_disable_key_helper") != "1" else { return }
    let helper = executableDirectory() + "/space-select"
    guard fm.isExecutableFile(atPath: helper),
          let state = try? statePath(),
          let hb = try? heartbeatPath(),
          let uDir = try? sessionUndoDir(session),
          let uFlag = try? undoFlagPath(session),
          let intent = try? intentPath() else {
        return
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: helper)
    proc.arguments = [state, hb, session, uDir, uFlag, intent]
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
}

private func handleStart() throws -> [String: Any] {
    let session = UUID().uuidString
    if let root = try? undoRootDir() {
        removeDirectoryIfExists(root)
    }
    if let cache = try? cacheDir() {
        removeDirectoryIfExists(cache + "/icons-v2")
    }
    pruneExpiredPasteStaging()
    pruneExpiredPastePlans()
    let state = SessionState(session: session, selected: [], confirmClear: false, undoBatches: [])
    try saveState(state)
    touchHeartbeat(session)
    launchSpaceHelper(session: session)
    return [
        "alfredworkflow": [
            "arg": "",
            "variables": ["clipSession": session]
        ]
    ]
}

// MARK: - Actions (Toggle, Delete, Undo, Clean All)

private func moveFileSafe(from src: String, to dst: String) {
    guard fm.fileExists(atPath: src) else { return }
    if fm.fileExists(atPath: dst) {
        try? fm.removeItem(atPath: dst)
    }
    do {
        try fm.moveItem(atPath: src, toPath: dst)
    } catch {
        if (try? fm.copyItem(atPath: src, toPath: dst)) != nil {
            try? fm.removeItem(atPath: src)
        }
    }
}

private func performDelete(keys: [String]?, state: inout SessionState) throws {
    let db = try ClipDB(readOnly: false)
    let isClearAll = (keys == nil)
    let undoRows = db.fetchUndoRows(keys: keys)

    let batchID = UUID().uuidString
    let batchDir = try sessionUndoDir(state.session) + "/" + batchID
    try fm.createDirectory(atPath: batchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    if !undoRows.isEmpty {
        let rowsData = try JSONEncoder().encode(undoRows)
        try rowsData.write(to: URL(fileURLWithPath: batchDir + "/rows.json"), options: .atomic)
    }

    try db.deleteRows(keys: keys)

    let tokens = undoRows.compactMap(\.dataHash).filter { isValidToken($0) }
    if isClearAll {
        let dataDir = mediaDirPath()
        if let entries = try? fm.contentsOfDirectory(atPath: dataDir) {
            for name in entries where isValidToken(name) {
                moveFileSafe(from: dataDir + "/" + name, to: batchDir + "/" + name)
            }
        }
    } else if !tokens.isEmpty {
        let stillUsed = db.usedTokens(among: tokens)
        for token in Set(tokens) where !stillUsed.contains(token) {
            if let src = mediaPath(token) {
                moveFileSafe(from: src, to: batchDir + "/" + token)
            }
        }
    }

    if !undoRows.isEmpty {
        state.undoBatches.append(UndoBatchMeta(id: batchID, count: undoRows.count, isClearAll: isClearAll))
    } else {
        try? fm.removeItem(atPath: batchDir)
    }

    if isClearAll {
        state.selected = []
        state.confirmClear = false
        if let stagingRoot = try? pasteStagingRootDir() {
            removeDirectoryIfExists(stagingRoot)
        }
        if let iconsRoot = try? iconCacheDir() {
            removeDirectoryIfExists(iconsRoot)
        }
        if let cache = try? cacheDir() {
            removeDirectoryIfExists(cache + "/paste-plans")
        }
    } else if let keys = keys {
        let removed = Set(keys)
        state.selected.removeAll { removed.contains($0) }
        state.confirmClear = false
    }
    try saveState(state)
}

private func performUndo(state: inout SessionState) throws {
    guard let last = state.undoBatches.popLast() else { return }
    let batchDir = try sessionUndoDir(state.session) + "/" + last.id
    let rowsURL = URL(fileURLWithPath: batchDir + "/rows.json")
    if let data = try? Data(contentsOf: rowsURL),
       let rows = try? JSONDecoder().decode([UndoRow].self, from: data) {
        let dataDir = mediaDirPath()
        if !fm.fileExists(atPath: dataDir) {
            try? fm.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        }
        if let files = try? fm.contentsOfDirectory(atPath: batchDir) {
            for name in files where name != "rows.json" && isValidToken(name) {
                let dst = dataDir + "/" + name
                if !fm.fileExists(atPath: dst) {
                    moveFileSafe(from: batchDir + "/" + name, to: dst)
                }
            }
        }
        let db = try ClipDB(readOnly: false)
        try db.restoreRows(rows)
    }
    try? fm.removeItem(atPath: batchDir)
    state.confirmClear = false
    try saveState(state)
}

private func clearCommandSearchBoxIfNeeded() {
    guard let alfred = NSRunningApplication.runningApplications(withBundleIdentifier: "com.runningwithcrayons.Alfred").first else {
        return
    }
    let axApp = AXUIElementCreateApplication(alfred.processIdentifier)
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
          let element = focused else {
        return
    }
    let axElement = element as! AXUIElement
    var valRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axElement, kAXValueAttribute as CFString, &valRef) == .success,
          let text = valRef as? String else {
        return
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let isCommandQuery = trimmed.range(
        of: "^(?:[:：](?:清空.*|撤销.*|恢复.*|清理.*|clean.*|clear.*|undo.*|qk|cx)?|clean(?:\\s+all)?|clear(?:\\s+all)?|清空(?:全部)?|undo|撤销)$",
        options: [.regularExpression, .caseInsensitive]
    ) != nil
    if isCommandQuery {
        AXUIElementSetAttributeValue(axElement, kAXValueAttribute as CFString, "" as CFTypeRef)
    }
}

private func handleAction(input: String, action: String) throws {
    var state = try loadActiveState()
    _ = consumeFreshIntent(expectedSession: state.session)
    switch action {
    case "toggle":
        state.confirmClear = false
        guard isValidKey(input) else { return }
        if let idx = state.selected.firstIndex(of: input) {
            state.selected.remove(at: idx)
        } else {
            let db = try ClipDB(readOnly: true)
            guard !db.findEntries(keys: [input]).isEmpty else { return }
            state.selected.append(input)
        }
        try saveState(state)

    case "delete":
        guard isValidKey(input) else { return }
        try performDelete(keys: [input], state: &state)

    case "delete_selected":
        guard !state.selected.isEmpty else { return }
        let targets = state.selected
        try performDelete(keys: targets, state: &state)

    case "ask_clear":
        state.confirmClear = true
        try saveState(state)

    case "cancel_clear":
        state.confirmClear = false
        try saveState(state)
        clearCommandSearchBoxIfNeeded()

    case "clear_all":
        try performDelete(keys: nil, state: &state)

    case "undo":
        try performUndo(state: &state)
        clearCommandSearchBoxIfNeeded()

    default:
        break
    }
}

// MARK: - Paste Engine

private func writeMediaToPasteboard(kind: Int, paths: [String]) throws {
    let items: [NSPasteboardItem]
    if kind == 2 {
        let urls: [URL] = try paths.map { path in
            guard path.hasPrefix("/"), fm.fileExists(atPath: path) else {
                throw ClipError.message(tr("有文件已移动或删除，请重新选择。", "One or more files were moved or deleted."))
            }
            return URL(fileURLWithPath: path)
        }
        items = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
    } else if paths.count == 1 {
        let path = paths[0]
        guard let encoded = loadImagePasteData(at: path) else {
            throw ClipError.message(tr("无法读取图片内容，请重新选择。", "Unable to read image data."))
        }
        let item = NSPasteboardItem()
        item.setData(encoded.png, forType: .png)
        item.setData(encoded.tiff, forType: .tiff)
        items = [item]
    } else {
        pruneExpiredPasteStaging()
        let batchDir = try pasteStagingRootDir() + "/" + UUID().uuidString
        try fm.createDirectory(atPath: batchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = Int(Date().timeIntervalSince1970)
        items = try paths.enumerated().map { index, path in
            guard let encoded = loadImagePasteData(at: path) else {
                throw ClipError.message(tr("无法读取图片内容，请重新选择。", "Unable to read image data."))
            }
            let fileURL = URL(fileURLWithPath: "\(batchDir)/Clipboard-\(stamp)-\(index + 1).png")
            try encoded.png.write(to: fileURL, options: .atomic)
            let item = NSPasteboardItem()
            item.setString(fileURL.absoluteString, forType: .fileURL)
            return item
        }
    }

    items.first?.setData(Data(), forType: transientType)
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    guard pasteboard.writeObjects(items) else {
        throw ClipError.message(tr(
            "无法写入\(kindNames[kind] ?? "媒体")剪贴板，请重新选择。",
            "Failed to write \((kindNames[kind] ?? "media").lowercased()) to clipboard."
        ))
    }
    if items.count > 1 {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    }
}

private func workflowOutput(arg: String, clipReady: String) -> [String: Any] {
    [
        "alfredworkflow": [
            "arg": arg,
            "variables": ["clipReady": clipReady]
        ]
    ]
}

private func cleanupSessionFiles(_ session: String) {
    if let p = try? statePath() { try? fm.removeItem(atPath: p) }
    if let p = try? heartbeatPath() { try? fm.removeItem(atPath: p) }
    if let p = try? intentPath() { try? fm.removeItem(atPath: p) }
    if let dir = try? sessionUndoDir(session) { removeDirectoryIfExists(dir) }
}

private enum PasteStep: Codable {
    case text(String)
    case image(String)
    case files([String])
}

private enum PreparedStep {
    case text(String)
    case image(png: Data, tiff: Data)
    case files([URL])
}

private final class LazyStepProvider: NSObject, NSPasteboardItemDataProvider {
    let step: PreparedStep
    var armed = false
    var lastReadAt: Date?

    init(_ step: PreparedStep) {
        self.step = step
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if armed {
            lastReadAt = Date()
        }
        switch step {
        case .text(let str):
            if type == .string {
                item.setString(str, forType: .string)
            }
        case .image(let png, let tiff):
            if type == .png {
                item.setData(png, forType: .png)
            } else if type == .tiff {
                item.setData(tiff, forType: .tiff)
            }
        case .files:
            break
        }
    }
}

private func writeEagerStep(_ step: PreparedStep, to pasteboard: NSPasteboard) -> Bool {
    pasteboard.clearContents()
    switch step {
    case .text(let str):
        let item = NSPasteboardItem()
        item.setString(str, forType: .string)
        item.setData(Data(), forType: transientType)
        return pasteboard.writeObjects([item])
    case .image(let png, let tiff):
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        item.setData(tiff, forType: .tiff)
        item.setData(Data(), forType: transientType)
        return pasteboard.writeObjects([item])
    case .files(let urls):
        guard !urls.isEmpty else { return false }
        let items = urls.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        items.first?.setData(Data(), forType: transientType)
        return pasteboard.writeObjects(items)
    }
}

private func postCmdV() {
    if let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true) {
        down.flags = .maskCommand
        down.post(tap: .cghidEventTap)
    }
    usleep(20_000)
    if let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) {
        up.flags = .maskCommand
        up.post(tap: .cghidEventTap)
    }
}

private func alfredWindowCount() -> Int {
    guard let alfred = NSRunningApplication.runningApplications(withBundleIdentifier: "com.runningwithcrayons.Alfred").first else {
        return 0
    }
    let axApp = AXUIElementCreateApplication(alfred.processIdentifier)
    var wins: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &wins) == .success,
          let arr = wins as? [AXUIElement] else {
        return 0
    }
    return arr.count
}

private func pumpRunLoop(for duration: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: duration)
    while true {
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        let before = Date()
        RunLoop.current.run(mode: .default, before: deadline)
        let after = deadline.timeIntervalSinceNow
        if after > 0 && Date().timeIntervalSince(before) < 0.005 {
            usleep(UInt32(min(after, 0.01) * 1_000_000))
        }
    }
}

private func handlePasteSequence(targetPID: pid_t, planPath: String) {
    let planData = try? Data(contentsOf: URL(fileURLWithPath: planPath))
    try? fm.removeItem(atPath: planPath)
    guard let planData = planData,
          let rawSteps = try? JSONDecoder().decode([PasteStep].self, from: planData),
          !rawSteps.isEmpty else {
        return
    }

    // Pre-encode all steps before pasting so there are zero I/O stalls between Cmd+V presses.
    var prepared: [PreparedStep] = []
    for step in rawSteps {
        switch step {
        case .text(let text):
            prepared.append(.text(text))
        case .image(let path):
            guard let encoded = loadImagePasteData(at: path) else {
                return
            }
            prepared.append(.image(png: encoded.png, tiff: encoded.tiff))
        case .files(let paths):
            guard !paths.isEmpty else { return }
            let urls = paths.filter { $0.hasPrefix("/") && fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
            guard urls.count == paths.count else { return }
            prepared.append(.files(urls))
        }
    }
    guard !prepared.isEmpty else { return }

    let hideDeadline = Date(timeIntervalSinceNow: 1.2)
    while alfredWindowCount() > 0 && Date() < hideDeadline {
        pumpRunLoop(for: 0.015)
    }
    pumpRunLoop(for: 0.06)

    let pasteboard = NSPasteboard.general
    var hasUnmaterializedLazy = false
    var lastPasted: PreparedStep?

    for (index, step) in prepared.enumerated() {
        if targetPID > 0,
           let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           frontPID != targetPID {
            break
        }

        let isLast = (index == prepared.count - 1)
        if isLast {
            guard writeEagerStep(step, to: pasteboard) else { break }
            hasUnmaterializedLazy = false
            lastPasted = step
            pumpRunLoop(for: 0.04)
            postCmdV()
            pumpRunLoop(for: 0.15)
        } else if case .files = step {
            // File URLs rely on eager write so AppKit synthesizes NSFilenamesPboardType cleanly.
            guard writeEagerStep(step, to: pasteboard) else { break }
            hasUnmaterializedLazy = false
            lastPasted = step
            pumpRunLoop(for: 0.04)
            postCmdV()
            pumpRunLoop(for: 0.35)
        } else {
            let lazyTypes: [NSPasteboard.PasteboardType]
            let minAfterPost: TimeInterval
            let settleAfterRead: TimeInterval
            switch step {
            case .text:
                lazyTypes = [.string]
                minAfterPost = 0.15
                settleAfterRead = 0.10
            case .image:
                lazyTypes = [.png, .tiff]
                minAfterPost = 0.25
                settleAfterRead = 0.18
            case .files:
                continue
            }

            pasteboard.clearContents()
            let provider = LazyStepProvider(step)
            let item = NSPasteboardItem()
            item.setData(Data(), forType: transientType)
            item.setDataProvider(provider, forTypes: lazyTypes)
            guard pasteboard.writeObjects([item]) else { break }
            hasUnmaterializedLazy = true
            lastPasted = step
            pumpRunLoop(for: 0.04)

            provider.armed = true
            let postTime = Date()
            postCmdV()

            let maxWait = Date(timeIntervalSinceNow: 1.2)
            while Date() < maxWait {
                pumpRunLoop(for: 0.015)
                let now = Date()
                if let readAt = provider.lastReadAt,
                   now.timeIntervalSince(postTime) >= minAfterPost,
                   now.timeIntervalSince(readAt) >= settleAfterRead {
                    break
                }
            }
        }
    }

    // Never leave a dangling lazy provider owned by an exiting process.
    if hasUnmaterializedLazy, let step = lastPasted {
        _ = writeEagerStep(step, to: pasteboard)
    }
}

private func launchPasteSequence(targetPID: pid_t, steps: [PasteStep]) throws {
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    guard fm.isExecutableFile(atPath: selfPath) else {
        throw ClipError.message(tr("无法启动多段粘贴任务。", "Unable to start sequential paste."))
    }
    let dir = try pastePlanDir()
    let planPath = dir + "/plan-" + UUID().uuidString + ".json"
    let data = try JSONEncoder().encode(steps)
    guard fm.createFile(atPath: planPath, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw ClipError.message(tr("无法写入粘贴任务。", "Unable to write paste plan."))
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: selfPath)
    proc.arguments = ["paste-seq", String(targetPID), planPath]
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        try? fm.removeItem(atPath: planPath)
        throw error
    }
}

private func buildPasteSteps(from rows: [ClipRow], pathsOnly: Bool, expandImageFiles: Bool) throws -> [PasteStep] {
    var coalesced: [PasteStep] = []
    var seenPathText: Set<String> = []
    var sealLastFiles = false

    func appendText(_ value: String) {
        sealLastFiles = false
        if case .text(let prev)? = coalesced.last {
            coalesced[coalesced.count - 1] = .text(prev + "\n" + value)
        } else {
            coalesced.append(.text(value))
        }
    }

    func appendFiles(_ group: [String]) {
        if !sealLastFiles, case .files(let prev)? = coalesced.last {
            var seen = Set(prev)
            var merged = prev
            for p in group where seen.insert(p).inserted { merged.append(p) }
            coalesced[coalesced.count - 1] = .files(merged)
        } else {
            var seen: Set<String> = []
            var unique: [String] = []
            for p in group where seen.insert(p).inserted { unique.append(p) }
            coalesced.append(.files(unique))
        }
        sealLastFiles = false
    }

    for row in rows {
        if row.kind == 0 {
            appendText(row.clip)
        } else if row.kind == 1 {
            guard let path = mediaPath(row.token), fm.fileExists(atPath: path) else {
                throw ClipError.message(tr("图片已从 Alfred 历史移除。", "Image is no longer in Alfred history."))
            }
            sealLastFiles = false
            coalesced.append(.image(path))
        } else if row.kind == 2 {
            guard let path = mediaPath(row.token) else {
                throw ClipError.message(tr("文件已从 Alfred 历史移除。", "File is no longer in Alfred history."))
            }
            let group = readFilePaths(path)
            if pathsOnly {
                guard !group.isEmpty else {
                    throw ClipError.message(tr("无法读取文件路径，请重新选择。", "Unable to read file paths."))
                }
                let unique = group.filter { seenPathText.insert($0).inserted }
                if !unique.isEmpty {
                    appendText(unique.joined(separator: "\n"))
                }
            } else {
                guard !group.isEmpty, group.allSatisfy({ fm.fileExists(atPath: $0) }) else {
                    throw ClipError.message(tr("有文件已移动或删除，请重新选择。", "One or more files were moved or deleted."))
                }
                if expandImageFiles && (rows.count > 1 || group.count > 1) {
                    var seenInRow: Set<String> = []
                    for filePath in group where seenInRow.insert(filePath).inserted {
                        if isImageFilePath(filePath, includeAnimated: false) {
                            sealLastFiles = false
                            coalesced.append(.image(filePath))
                        } else if isImageFilePath(filePath, includeAnimated: true) {
                            // Keep animated GIFs as individual file steps so each pastes sequentially without flattening.
                            coalesced.append(.files([filePath]))
                            sealLastFiles = true
                        } else {
                            appendFiles([filePath])
                        }
                    }
                } else {
                    appendFiles(group)
                }
            }
        }
    }

    return coalesced
}

private func handlePaste(input: String, command: String) -> [String: Any] {
    do {
        let state = try loadActiveState()
        if command == "paste", let intent = consumeFreshIntent(expectedSession: state.session) {
            if intent == "toggle" {
                if isValidKey(input) {
                    try handleAction(input: input, action: "toggle")
                }
                return workflowOutput(arg: "", clipReady: "stay")
            }
            if intent == "delete" {
                if !state.selected.isEmpty {
                    try handleAction(input: input, action: "delete_selected")
                } else if isValidKey(input) {
                    try handleAction(input: input, action: "delete")
                }
                return workflowOutput(arg: "", clipReady: "stay")
            }
        }
        let copyOnly = (command == "copy")
        let pathsOnly = (command == "paste_paths")
        let targetKeys = (!copyOnly && !state.selected.isEmpty) ? state.selected : [input]
        guard !targetKeys.isEmpty, targetKeys.allSatisfy(isValidKey) else {
            throw ClipError.message(tr("请先选择要粘贴的条目。", "Select at least one item to paste."))
        }
        let db = try ClipDB(readOnly: true)
        let rows = db.findEntries(keys: targetKeys)
        guard rows.count == targetKeys.count, !rows.isEmpty else {
            throw ClipError.message(tr("条目已从 Alfred 历史移除，请重新选择。", "Item is no longer in Alfred history."))
        }
        if pathsOnly && !rows.contains(where: { $0.kind == 2 }) {
            throw ClipError.message(tr("仅包含文件条目时支持粘贴路径。", "Paste paths is available only when files are selected."))
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let isFinder = (frontApp?.bundleIdentifier == "com.apple.finder")
        let expandImageFiles = !pathsOnly && !copyOnly && !isFinder
        let steps = try buildPasteSteps(from: rows, pathsOnly: pathsOnly, expandImageFiles: expandImageFiles)
        guard !steps.isEmpty else {
            throw ClipError.message(tr("请先选择要粘贴的条目。", "Select at least one item to paste."))
        }

        let output: [String: Any]
        if steps.count == 1, let only = steps.first {
            switch only {
            case .text(let text):
                output = workflowOutput(arg: text, clipReady: "1")
            case .image(let path):
                try writeMediaToPasteboard(kind: 1, paths: [path])
                output = workflowOutput(arg: "", clipReady: copyOnly ? "copied" : "media")
            case .files(let paths):
                try writeMediaToPasteboard(kind: 2, paths: paths)
                output = workflowOutput(arg: "", clipReady: copyOnly ? "copied" : "media")
            }
        } else {
            let imagePaths: [String] = steps.compactMap {
                if case .image(let path) = $0 { return path }
                return nil
            }
            let allImages = (imagePaths.count == steps.count)
            if allImages && (copyOnly || isFinder) {
                try writeMediaToPasteboard(kind: 1, paths: imagePaths)
                output = workflowOutput(arg: "", clipReady: copyOnly ? "copied" : "media")
            } else {
                let targetPID: pid_t = (frontApp?.bundleIdentifier == "com.runningwithcrayons.Alfred")
                    ? 0
                    : (frontApp?.processIdentifier ?? 0)
                try launchPasteSequence(targetPID: targetPID, steps: steps)
                output = workflowOutput(arg: "", clipReady: "media-seq")
            }
        }

        cleanupSessionFiles(state.session)
        return output
    } catch let ClipError.message(msg) {
        return workflowOutput(arg: msg, clipReady: "0")
    } catch {
        return workflowOutput(arg: tr("条目已不可用，请重新打开历史并选择。", "Item is no longer available. Reopen ClipSelect and try again."), clipReady: "0")
    }
}

// MARK: - List & Command Palette Rendering

private func buildItem(
    uid: String,
    title: String,
    subtitle: String,
    arg: String = "",
    valid: Bool = true,
    autocomplete: String? = nil,
    iconPath: String? = nil,
    iconIsFileIcon: Bool = false,
    quicklookURL: String? = nil,
    text: [String: String]? = nil,
    variables: [String: String]? = nil,
    mods: [String: Any]? = nil
) -> [String: Any] {
    var item: [String: Any] = [
        "uid": uid,
        "title": title,
        "subtitle": subtitle,
        "arg": arg,
        "valid": valid
    ]
    if let autocomplete = autocomplete { item["autocomplete"] = autocomplete }
    if let iconPath = iconPath {
        item["icon"] = iconIsFileIcon ? ["type": "fileicon", "path": iconPath] : ["path": iconPath]
    }
    if let quicklookURL = quicklookURL { item["quicklookurl"] = quicklookURL }
    if let text = text { item["text"] = text }
    if let variables = variables { item["variables"] = variables }
    if let mods = mods { item["mods"] = mods }
    return item
}

private func renderCommandPalette(search: String, summary: CountSummary, state: SessionState, iconsDir: String) -> [[String: Any]] {
    let rawCmd = String(search.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let disabledMods: [String: Any] = ["cmd": ["valid": false], "ctrl": ["valid": false]]

    struct PaletteEntry {
        let keys: [String]
        let item: [String: Any]
    }

    var entries: [PaletteEntry] = []

    func addFilter(uid: String, title: String, subtitle: String, autocomplete: String, iconKind: String, keys: [String]) {
        let icon = renderIconPath(for: IconSpec(id: uid, kind: iconKind, path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
        entries.append(PaletteEntry(
            keys: keys,
            item: buildItem(
                uid: uid,
                title: title,
                subtitle: subtitle,
                valid: false,
                autocomplete: autocomplete,
                iconPath: icon,
                mods: disabledMods
            )
        ))
    }

    addFilter(
        uid: "clipselect-cmd-text",
        title: tr(":文字", ":text"),
        subtitle: tr("仅看文字与链接 · \(summary.text) 条", "Show text and links only · \(summary.text)"),
        autocomplete: tr(":文字 ", ":text "),
        iconKind: "text",
        keys: ["文字", "text", "wz", "w"]
    )
    addFilter(
        uid: "clipselect-cmd-image",
        title: tr(":图片", ":image"),
        subtitle: tr("仅看图片 · \(summary.image) 张", "Show images only · \(summary.image)"),
        autocomplete: tr(":图片 ", ":image "),
        iconKind: "image",
        keys: ["图片", "image", "img", "tp", "t"]
    )
    addFilter(
        uid: "clipselect-cmd-file",
        title: tr(":文件", ":file"),
        subtitle: tr("仅看文件 · \(summary.file) 条", "Show files only · \(summary.file)"),
        autocomplete: tr(":文件 ", ":file "),
        iconKind: "file",
        keys: ["文件", "file", "wj", "f"]
    )

    if !state.selected.isEmpty {
        let uid = "clipselect-cmd-delete-selected"
        let icon = renderIconPath(for: IconSpec(id: uid, kind: "delete", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
        entries.append(PaletteEntry(
            keys: ["删除", "删除所选", "del", "delete", "sc"],
            item: buildItem(
                uid: uid,
                title: tr(":删除所选  ·  \(state.selected.count) 条", ":delete  ·  \(state.selected.count) selected"),
                subtitle: tr("批量删除已勾选的历史条目 · ⌘Z 可撤销", "Delete selected history items · ⌘Z to undo"),
                arg: "selected",
                valid: true,
                iconPath: icon,
                variables: ["clipCommand": "manage", "clipAction": "delete_selected"],
                mods: disabledMods
            )
        ))
    }

    if let last = state.undoBatches.last {
        let uid = "clipselect-cmd-undo"
        let icon = renderIconPath(for: IconSpec(id: uid, kind: "undo", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
        entries.append(PaletteEntry(
            keys: ["撤销", "恢复", "undo", "cx", "u"],
            item: buildItem(
                uid: uid,
                title: tr(":撤销  ·  恢复 \(last.count) 条历史", ":undo  ·  Restore \(last.count) \(last.count == 1 ? "item" : "items")"),
                subtitle: tr(
                    "撤销上次\(last.isClearAll ? "清空" : "删除")（快捷键 ⌘Z）",
                    "Undo last \(last.isClearAll ? "clean all" : "delete") (shortcut ⌘Z)"
                ),
                arg: "undo",
                valid: true,
                iconPath: icon,
                variables: ["clipCommand": "manage", "clipAction": "undo"],
                mods: disabledMods
            )
        ))
    }

    if summary.total > 0 {
        let uid = "clipselect-cmd-clear"
        let icon = renderIconPath(for: IconSpec(id: uid, kind: "clear", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
        let detail = summary.breakdown.isEmpty ? "" : tr("（\(summary.breakdown)）", " (\(summary.breakdown))")
        entries.append(PaletteEntry(
            keys: ["清空", "清空全部", "清理", "clean", "clean all", "clear", "qk", "c"],
            item: buildItem(
                uid: uid,
                title: tr(":清空  ·  清空全部历史（共 \(summary.total) 条）", ":clear  ·  Clean All History (\(summary.total) items)"),
                subtitle: tr("清空全部剪贴板历史\(detail) · 回车二次确认", "Remove all clipboard history\(detail) · ↵ to confirm"),
                arg: "ask",
                valid: true,
                iconPath: icon,
                variables: ["clipCommand": "manage", "clipAction": "ask_clear"],
                mods: disabledMods
            )
        ))
    }

    if rawCmd.isEmpty {
        return entries.map(\.item)
    }
    return entries.filter { entry in
        entry.keys.contains { $0.hasPrefix(rawCmd) || $0.contains(rawCmd) }
    }.map(\.item)
}

private func parseCategoryKind(_ label: String) -> Int? {
    switch label.lowercased() {
    case "文字", "text": return 0
    case "图片", "image", "img": return 1
    case "文件", "file": return 2
    default: return nil
    }
}

private func handleList(query: String) -> [String: Any] {
    do {
        var state = try loadActiveState()
        touchHeartbeat(state.session)
        let db = try ClipDB(readOnly: true)
        let summary = db.countSummary()
        let iconsDir = try iconCacheDir()

        func response(_ items: [[String: Any]]) -> [String: Any] {
            [
                "skipknowledge": true,
                "rerun": 0.15,
                "variables": ["clipSession": state.session],
                "items": items
            ]
        }

        // 1. Clean All two-step confirmation view
        if state.confirmClear {
            if summary.total == 0 {
                state.confirmClear = false
                try? saveState(state)
            } else {
                let clearIcon = renderIconPath(for: IconSpec(id: "confirm-clear", kind: "clear", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
                let cancelIcon = renderIconPath(for: IconSpec(id: "cancel-clear", kind: "cancel", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
                let disabledMods: [String: Any] = ["cmd": ["valid": false], "ctrl": ["valid": false], "alt": ["valid": false]]
                let breakdownPrefix = summary.breakdown.isEmpty ? "" : summary.breakdown + " · "
                return response([
                    buildItem(
                        uid: "clipselect-confirm-clear",
                        title: tr("确认清空全部剪贴板历史  ·  共 \(summary.total) 条", "Confirm Clean All History  ·  \(summary.total) items"),
                        subtitle: tr(
                            "\(breakdownPrefix)关闭窗口前可按 ⌘Z 撤销，回车立即清空",
                            "\(breakdownPrefix)Press ⌘Z before closing to undo · ↵ to clear"
                        ),
                        arg: "all",
                        valid: true,
                        iconPath: clearIcon,
                        variables: ["clipCommand": "manage", "clipAction": "clear_all"],
                        mods: disabledMods
                    ),
                    buildItem(
                        uid: "clipselect-cancel-clear",
                        title: tr("取消清空", "Cancel"),
                        subtitle: tr("返回剪贴板历史 · 或按 Esc 退出", "Return to clipboard history · or press Esc"),
                        arg: "cancel",
                        valid: true,
                        iconPath: cancelIcon,
                        variables: ["clipCommand": "manage", "clipAction": "cancel_clear"],
                        mods: disabledMods
                    )
                ])
            }
        }

        // 2. Empty history (with instant post-clear Undo rescue!)
        if summary.total == 0 {
            if let last = state.undoBatches.last {
                let undoIcon = renderIconPath(for: IconSpec(id: "empty-undo", kind: "undo", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
                return response([
                    buildItem(
                        uid: "clipselect-undo-empty",
                        title: tr("已清空 \(last.count) 条历史  ·  按 ⌘Z 或回车撤销", "Cleared \(last.count) items  ·  Press ⌘Z or ↵ to Undo"),
                        subtitle: tr("按 Esc 关闭窗口后将彻底清除临时备份", "Temporary backup is purged permanently when Alfred closes"),
                        arg: "undo",
                        valid: true,
                        iconPath: undoIcon,
                        variables: ["clipCommand": "manage", "clipAction": "undo"],
                        mods: ["cmd": ["valid": false], "ctrl": ["valid": false]]
                    )
                ])
            }
            let emptyIcon = renderIconPath(for: IconSpec(id: "empty", kind: "empty", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
            return response([
                buildItem(
                    uid: "clipselect-empty",
                    title: tr("剪贴板历史为空", "Clipboard History Is Empty"),
                    subtitle: tr("复制文字、图片或文件后，就会出现在这里", "Copy text, images, or files and they will appear here"),
                    valid: false,
                    iconPath: emptyIcon
                )
            ])
        }

        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // 3. Parse category filter (:文字 / :图片 / :文件 / :text / :image / :file) vs Command Palette (:)
        var categoryKind: Int? = nil
        var term = search
        let searchRange = NSRange(search.startIndex..., in: search)
        if let match = categoryFilterRegex.firstMatch(in: search, range: searchRange),
           let fullRange = Range(match.range, in: search),
           let kindRange = Range(match.range(at: 1), in: search),
           let parsedKind = parseCategoryKind(String(search[kindRange])) {
            categoryKind = parsedKind
            term = String(search[fullRange.upperBound...])
        } else if search.hasPrefix(":") || search.hasPrefix("：") {
            let palette = renderCommandPalette(search: search, summary: summary, state: state, iconsDir: iconsDir)
            if !palette.isEmpty {
                return response(palette)
            }
        }

        let normalizedTerm = term.precomposedStringWithCanonicalMapping.lowercased()
        let wantsClear = search.range(of: "^(clean(\\s+all)?|clear(\\s+all)?|清空(全部)?)$", options: [.regularExpression, .caseInsensitive]) != nil
        let wantsUndo = search.range(of: "^(undo|撤销)$", options: [.regularExpression, .caseInsensitive]) != nil

        // 4. Prune deleted keys from state.selected and determine multi-select capabilities
        var selectedRows: [ClipRow] = []
        if !state.selected.isEmpty {
            selectedRows = db.findEntries(keys: state.selected)
            let existingSet = Set(selectedRows.map(\.key))
            let pruned = state.selected.filter { existingSet.contains($0) }
            if pruned.count != state.selected.count {
                state.selected = pruned
                try? saveState(state)
            }
        }
        let picking = !state.selected.isEmpty
        let selectedKinds = Set(selectedRows.map(\.kind))
        let selectedViews = selectedRows.map { (row: $0, view: describeEntry($0)) }
        let selectedSummary: String = {
            var texts = 0, images = 0, files = 0
            for item in selectedViews {
                if item.view.iconKind == "image" {
                    images += 1
                } else if item.row.kind == 0 {
                    texts += 1
                } else {
                    files += 1
                }
            }
            var parts: [String] = []
            if images > 0 { parts.append(tr("\(images)图", "\(images) img")) }
            if texts > 0 { parts.append(tr("\(texts)文", "\(texts) text")) }
            if files > 0 { parts.append(tr("\(files)文件", "\(files) \(files == 1 ? "file" : "files")")) }
            return parts.joined(separator: isZH ? " " : ", ")
        }()
        let allSelectedAvailable = selectedViews.allSatisfy { !$0.view.unavailable }
        let selectedFileViews = selectedViews.filter { $0.row.kind == 2 }
        let allSelectedFilesHavePaths = !selectedFileViews.isEmpty && selectedFileViews.allSatisfy { !$0.view.paths.isEmpty }
        let allNonFileSelectedAvailable = selectedViews.allSatisfy { $0.row.kind == 2 || !$0.view.unavailable }
        let canPasteSelected = picking && allSelectedAvailable
        let canPasteSelectedPaths = picking && allSelectedFilesHavePaths && allNonFileSelectedAvailable

        // 5. Query and render clipboard items
        let rows = db.queryEntries(categoryKind: categoryKind, term: normalizedTerm, limit: (normalizedTerm.isEmpty && categoryKind != 1) ? 75 : nil)
        var items: [[String: Any]] = []

        for row in rows {
            let view = describeEntry(row)
            if categoryKind == 1 && view.iconKind != "image" { continue }
            if row.kind != 0 && !normalizedTerm.isEmpty {
                let extraImageTerms = view.iconKind == "image" ? ["图片", "image", "img"] : []
                let haystacks = (kindSearchTerms[row.kind] ?? []) + extraImageTerms + [view.label, view.title] + view.names
                let matched = haystacks.contains { $0.precomposedStringWithCanonicalMapping.lowercased().contains(normalizedTerm) }
                if !matched { continue }
            }

            let order = (state.selected.firstIndex(of: row.key).map { $0 + 1 }) ?? 0
            let metaTail = [view.detail, row.source, relativeTime(row.stamp)].filter { !$0.isEmpty }.joined(separator: " · ")
            let metadata = metaTail.isEmpty ? "[\(view.label)]" : "[\(view.label)] \(metaTail)"

            let hint: String
            if view.unavailable {
                hint = view.missing > 0
                    ? tr("\(view.missing) 项已移动或删除", "\(view.missing) moved or deleted")
                    : tr("原内容已不可用", "Original item unavailable")
            } else if picking {
                let totalSel = state.selected.count
                let breakdownTag = selectedSummary.isEmpty ? "" : tr("（\(selectedSummary)）", " (\(selectedSummary))")
                let prefix = order > 0
                    ? tr("已选 \(order)/\(totalSel)\(breakdownTag)", "Selected \(order)/\(totalSel)\(breakdownTag)")
                    : tr("已选 \(totalSel) 项\(breakdownTag)", "\(totalSel) selected\(breakdownTag)")
                if canPasteSelected {
                    let pasteHint = canPasteSelectedPaths
                        ? tr("↵ 粘贴 · ⇧↵ 贴路径", "↵ Paste · ⇧↵ Paths")
                        : tr("↵ 粘贴", "↵ Paste")
                    hint = order > 0
                        ? tr("\(prefix) · \(pasteHint) · ⌘⌫ 删除", "\(prefix) · \(pasteHint) · ⌘⌫ Delete")
                        : tr("\(prefix) · 空格勾选 · \(pasteHint) · ⌘⌫ 删除", "\(prefix) · Space Select · \(pasteHint) · ⌘⌫ Delete")
                } else if canPasteSelectedPaths {
                    hint = tr("\(prefix)（含失效文件）· ⇧↵ 贴路径 · ⌘⌫ 删除", "\(prefix) (missing files) · ⇧↵ Paths · ⌘⌫ Delete")
                } else {
                    hint = tr("\(prefix)（含失效项）· ⌘⌫ 批量删除", "\(prefix) (unavailable items) · ⌘⌫ Delete")
                }
            } else {
                hint = ""
            }
            let subtitle = hint.isEmpty ? metadata : "\(hint)　·　\(metadata)"

            let itemValid = picking ? canPasteSelected : !view.unavailable
            let itemVariables = ["clipCommand": "paste"]

            var mods: [String: Any] = [
                "cmd": [
                    "valid": true,
                    "subtitle": order > 0 ? tr("取消勾选（空格）", "Unselect (Space)") : tr("勾选这条（空格）", "Select item (Space)"),
                    "variables": ["clipCommand": "toggle"]
                ],
                "ctrl": [
                    "valid": true,
                    "subtitle": picking
                        ? tr("删除已选的 \(state.selected.count) 条历史（⌘Z 可撤销）", "Delete \(state.selected.count) selected items (⌘Z to undo)")
                        : tr("删除这条历史（⌘Z 可撤销）", "Delete this item (⌘Z to undo)"),
                    "variables": ["clipCommand": "manage", "clipAction": picking ? "delete_selected" : "delete"]
                ]
            ]
            if row.kind != 0 && !picking {
                mods["alt"] = [
                    "valid": !view.unavailable,
                    "subtitle": view.unavailable ? hint : tr("复制原\(view.label) · 稍后按 ⌘V 粘贴", "Copy \(view.label.lowercased()) · paste later with ⌘V"),
                    "variables": ["clipCommand": "copy"]
                ]
            }
            if canPasteSelectedPaths {
                let shiftSub = selectedKinds == [2]
                    ? tr("按勾选顺序粘贴已选 \(state.selected.count) 项的文件路径文本", "Paste file paths for \(state.selected.count) selected items in order")
                    : tr("按勾选顺序粘贴已选 \(state.selected.count) 项（文件以路径文本粘贴）", "Paste \(state.selected.count) selected items in order (files as paths)")
                mods["shift"] = [
                    "valid": true,
                    "subtitle": shiftSub,
                    "variables": ["clipCommand": "paste_paths"]
                ]
            } else if !picking && row.kind == 2 {
                mods["shift"] = [
                    "valid": !view.paths.isEmpty,
                    "subtitle": view.paths.count > 1
                        ? tr("粘贴这 \(view.paths.count) 个文件的路径文本", "Paste paths for \(view.paths.count) files as text")
                        : tr("粘贴文件路径文本", "Paste file path as text"),
                    "variables": ["clipCommand": "paste_paths"]
                ]
            }

            let uid = "clipselect-\(row.key)"
            let renderedIcon = renderIconPath(
                for: IconSpec(id: uid, kind: view.iconKind, path: view.iconPath, order: order, picking: picking, disabled: view.unavailable),
                cacheDir: iconsDir
            )
            let copyText = row.kind == 0 ? row.clip : (view.paths.isEmpty ? view.title : view.paths.joined(separator: "\n"))
            var textPayload: [String: String] = ["copy": copyText]
            if row.kind == 0 { textPayload["largetype"] = row.clip }

            items.append(buildItem(
                uid: uid,
                title: view.title,
                subtitle: subtitle,
                arg: row.key,
                valid: itemValid,
                iconPath: renderedIcon ?? view.iconPath,
                iconIsFileIcon: renderedIcon == nil && view.iconIsFileIcon,
                quicklookURL: view.quicklookURL,
                text: textPayload,
                variables: itemVariables,
                mods: mods
            ))
            if items.count == 75 { break }
        }

        // 6. Contextual top command only when user explicitly typed clean/undo keywords
        if !picking && wantsClear {
            let icon = renderIconPath(for: IconSpec(id: "clear-all", kind: "clear", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
            let detail = summary.breakdown.isEmpty ? "" : tr("（\(summary.breakdown)）", " (\(summary.breakdown))")
            items.insert(buildItem(
                uid: "clipselect-clear-all",
                title: tr("清空全部历史…", "Clean All History…"),
                subtitle: tr("共 \(summary.total) 条\(detail) · 回车进入二次确认", "\(summary.total) items\(detail) · ↵ to confirm"),
                arg: "ask",
                valid: true,
                iconPath: icon,
                variables: ["clipCommand": "manage", "clipAction": "ask_clear"],
                mods: ["cmd": ["valid": false], "ctrl": ["valid": false]]
            ), at: 0)
        } else if !picking && wantsUndo, let last = state.undoBatches.last {
            let icon = renderIconPath(for: IconSpec(id: "undo-top", kind: "undo", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
            items.insert(buildItem(
                uid: "clipselect-undo-top",
                title: tr(
                    "撤销上次\(last.isClearAll ? "清空" : "删除")  ·  恢复 \(last.count) 条历史",
                    "Undo \(last.isClearAll ? "Clean All" : "Delete")  ·  Restore \(last.count) \(last.count == 1 ? "item" : "items")"
                ),
                subtitle: tr("回车或按 ⌘Z 立即恢复", "Press ↵ or ⌘Z to restore"),
                arg: "undo",
                valid: true,
                iconPath: icon,
                variables: ["clipCommand": "manage", "clipAction": "undo"],
                mods: ["cmd": ["valid": false], "ctrl": ["valid": false]]
            ), at: 0)
        }

        if items.isEmpty {
            let emptyIcon = renderIconPath(for: IconSpec(id: "nomatch", kind: "empty", path: nil, order: 0, picking: false, disabled: false), cacheDir: iconsDir)
            items.append(buildItem(
                uid: "clipselect-empty",
                title: tr("没有找到匹配内容", "No Matching Items"),
                subtitle: tr("输入 : 打开命令面板（:文字 / :图片 / :文件 / :清空）", "Type : for command palette (:text / :image / :file / :clear)"),
                valid: false,
                iconPath: emptyIcon,
                mods: ["cmd": ["valid": false], "ctrl": ["valid": false]]
            ))
        }

        return response(items)
    } catch ClipError.missingDatabase {
        return [
            "items": [
                [
                    "title": tr("未找到 Alfred 剪贴板历史数据库", "Alfred Clipboard History Database Not Found"),
                    "subtitle": tr(
                        "请先在 Alfred Preferences → Features → Clipboard History 中开启剪贴板历史",
                        "Enable Clipboard History in Alfred Preferences → Features → Clipboard History"
                    ),
                    "valid": false
                ]
            ]
        ]
    } catch {
        return [
            "items": [
                [
                    "title": tr("无法读取 Alfred 剪贴板历史", "Unable to Read Alfred Clipboard History"),
                    "subtitle": tr("请重新打开剪贴板多选工作流", "Please reopen ClipSelect and try again"),
                    "valid": false
                ]
            ]
        ]
    }
}

// MARK: - CLI Entrypoint

private func writeJSON(_ object: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: []) {
        FileHandle.standardOutput.write(data)
    }
}

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "list"
let input = args.count > 2 ? args[2] : ""
let command = args.count > 3 ? args[3] : "paste"

switch mode {
case "start":
    if let output = try? handleStart() {
        writeJSON(output)
    }
case "list":
    writeJSON(handleList(query: input))
case "toggle":
    try? handleAction(input: input, action: "toggle")
case "action":
    try? handleAction(input: input, action: command)
case "paste":
    writeJSON(handlePaste(input: input, command: command))
case "paste-seq":
    let targetPID = pid_t(Int32(input) ?? 0)
    if args.count > 3 {
        handlePasteSequence(targetPID: targetPID, planPath: args[3])
    }
default:
    break
}
