import Foundation
import SQLite3

/// Reads per-generation token usage from Antigravity's local conversation
/// databases (`~/.gemini/antigravity*/conversations/<id>.db`, written by both
/// the desktop app and the CLI). Strictly read-only.
///
/// Each `gen_metadata` row is one model call, stored as a protobuf without a
/// published schema. Fields used (measured 2026-12-22 over 740 calls):
///   2            packed step indices; the first one dates the call
///   1.19 / 1.28  model id / requested model id
///   1.4          usage: 2 uncached input, 3 output (thinking included),
///                4 cache write, 5 cache read, 7 response id
/// and `steps.metadata` field 1 is the step's creation time (1 = seconds).
enum AntigravityUsageReader {
    struct Generation: Equatable {
        let responseID: String?
        let date: Date
        let model: String?
        let inputTokens: Int
        let cacheWriteTokens: Int
        let cacheReadTokens: Int
        let outputTokens: Int

        var totalTokens: Int { inputTokens + cacheWriteTokens + cacheReadTokens + outputTokens }
    }

    /// Changes whenever the database or its write-ahead log does.
    struct Signature: Equatable {
        let size: Int
        let modified: Date
        let walSize: Int
        let walModified: Date?

        var lastModified: Date { max(modified, walModified ?? .distantPast) }
    }

    /// Conversation databases under `root` (`~/.gemini`), for every Antigravity
    /// flavor: `antigravity` (desktop app), `antigravity-cli`, …
    static func databases(in root: URL, fileManager: FileManager = .default) -> [URL] {
        let homes = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return homes
            .filter { $0.lastPathComponent.hasPrefix("antigravity") }
            .flatMap { home in
                (try? fileManager.contentsOfDirectory(
                    at: home.appendingPathComponent("conversations"),
                    includingPropertiesForKeys: nil
                )) ?? []
            }
            .filter { $0.pathExtension == "db" }
            .sorted { $0.path < $1.path }
    }

    static func signature(of url: URL, fileManager: FileManager = .default) -> Signature? {
        func stat(_ path: String) -> (size: Int, modified: Date)? {
            guard let attributes = try? fileManager.attributesOfItem(atPath: path),
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            return ((attributes[.size] as? NSNumber)?.intValue ?? 0, modified)
        }
        guard let main = stat(url.path) else { return nil }
        let wal = stat(url.path + "-wal")
        return Signature(size: main.size, modified: main.modified, walSize: wal?.size ?? 0, walModified: wal?.modified)
    }

    /// Every call in one database, or nil when it can't be read right now
    /// (busy, mid-checkpoint, unknown schema); the caller keeps its last result.
    static func generations(in url: URL, fallbackDate: Date) -> [Generation]? {
        // The files are in WAL mode. Without a `-wal` file a read-only
        // connection can't open them (it may not create the `-shm`), and there
        // is nothing outside the main file, so read that as immutable.
        let hasWAL = FileManager.default.fileExists(atPath: url.path + "-wal")
        return (hasWAL ? read(url, immutable: false, fallbackDate: fallbackDate) : nil)
            ?? read(url, immutable: true, fallbackDate: fallbackDate)
    }

    private static func read(_ url: URL, immutable: Bool, fallbackDate: Date) -> [Generation]? {
        var handle: OpaquePointer?
        let uri = url.absoluteString + (immutable ? "?immutable=1" : "?mode=ro")
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(handle, 250)

        var calls: OpaquePointer?
        var step: OpaquePointer?
        defer {
            sqlite3_finalize(calls)
            sqlite3_finalize(step)
        }
        guard sqlite3_prepare_v2(handle, "SELECT data FROM gen_metadata ORDER BY idx", -1, &calls, nil) == SQLITE_OK,
              sqlite3_prepare_v2(handle, "SELECT metadata FROM steps WHERE idx = ?", -1, &step, nil) == SQLITE_OK else { return nil }

        func stepDate(_ index: UInt64) -> Date? {
            guard let index = Int64(exactly: index) else { return nil }
            sqlite3_reset(step)
            sqlite3_bind_int64(step, 1, index)
            guard sqlite3_step(step) == SQLITE_ROW,
                  let metadata = blob(step),
                  let seconds = ProtoFields(metadata)?.message(1)?.varint(1),
                  seconds > 0, seconds < 100_000_000_000 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }

        var generations: [Generation] = []
        var lastDate: Date?
        while true {
            switch sqlite3_step(calls) {
            case SQLITE_ROW:
                guard let data = blob(calls), let row = ProtoFields(data) else { continue }
                // A call whose step is gone is dated like the one before it.
                let date = row.firstPackedVarint(2).flatMap(stepDate) ?? lastDate ?? fallbackDate
                lastDate = date
                if let generation = generation(from: row, date: date) { generations.append(generation) }
            case SQLITE_DONE:
                return generations
            default:
                return nil
            }
        }
    }

    private static func generation(from row: ProtoFields, date: Date) -> Generation? {
        guard let call = row.message(1), let usage = call.message(4) else { return nil }
        let generation = Generation(
            responseID: usage.string(7),
            date: date,
            model: call.string(19) ?? call.string(28),
            inputTokens: usage.count(2),
            cacheWriteTokens: usage.count(4),
            cacheReadTokens: usage.count(5),
            outputTokens: usage.count(3)
        )
        return generation.totalTokens > 0 ? generation : nil
    }

    private static func blob(_ statement: OpaquePointer?) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }
}

/// One decoded protobuf message level: just enough wire format to pick known
/// field numbers out of a message. nil when the bytes aren't a valid message.
struct ProtoFields {
    private var varints: [Int: UInt64] = [:]
    private var bytes: [Int: Data] = [:]

    /// The first occurrence of a repeated field wins.
    init?(_ data: Data) {
        var index = data.startIndex
        while index < data.endIndex {
            guard let tag = Self.readVarint(data, &index), let field = Int(exactly: tag >> 3), field > 0 else { return nil }
            switch tag & 7 {
            case 0:
                guard let value = Self.readVarint(data, &index) else { return nil }
                if varints[field] == nil { varints[field] = value }
            case 1, 5:
                let width = tag & 7 == 1 ? 8 : 4
                guard data.endIndex - index >= width else { return nil }
                index += width
            case 2:
                guard let raw = Self.readVarint(data, &index), let length = Int(exactly: raw),
                      length <= data.endIndex - index else { return nil }
                if bytes[field] == nil { bytes[field] = data[index..<index + length] }
                index += length
            default:
                return nil
            }
        }
    }

    func varint(_ field: Int) -> UInt64? { varints[field] }

    /// A token count; absent (proto3 zero) or absurd values read as 0.
    func count(_ field: Int) -> Int {
        guard let value = varints[field], value < 1_000_000_000 else { return 0 }
        return Int(value)
    }

    func string(_ field: Int) -> String? {
        guard let data = bytes[field], !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func message(_ field: Int) -> ProtoFields? { bytes[field].flatMap(ProtoFields.init) }

    func firstPackedVarint(_ field: Int) -> UInt64? {
        if let value = varints[field] { return value }
        guard let data = bytes[field] else { return nil }
        var index = data.startIndex
        return Self.readVarint(data, &index)
    }

    private static func readVarint(_ data: Data, _ index: inout Data.Index) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < data.endIndex, shift < 64 {
            let byte = data[index]
            index += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
