import Foundation

public enum PKGArchiveError: Error, LocalizedError, Equatable {
    case truncatedHeader
    case invalidMagic(String)
    case truncatedEntryTable
    case outOfBoundsEntry(String)

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader:
            return "PKG archive header is truncated."
        case .invalidMagic(let magic):
            return "Invalid PKG archive magic: \(magic)"
        case .truncatedEntryTable:
            return "PKG archive entry table is truncated."
        case .outOfBoundsEntry(let path):
            return "PKG entry out of bounds: \(path)"
        }
    }
}

/// Metadata for a single file stored inside a Wallpaper Engine `.pkg` archive.
public struct PKGEntry: Equatable, Sendable {
    public let path: String
    public let offset: Int
    public let size: Int

    public init(path: String, offset: Int, size: Int) {
        self.path = path
        self.offset = offset
        self.size = size
    }
}

/// Clean-room binary reader for Wallpaper Engine `PKGV0001`..`PKGV0022` `.pkg` archives.
///
/// Binary layout:
/// - `[UInt32 magicLength][UTF-8 magic ("PKGV....")]`
/// - `[UInt32 entryCount]`
/// - `entryCount` entries of `[UInt32 pathLength][UTF-8 path][UInt32 offset][UInt32 size]`
/// - Contiguous payload region starting immediately after the entry table (`dataStartOffset`).
public struct PKGArchive: Sendable {
    public let version: String
    public let entries: [PKGEntry]
    private let data: Data
    private let dataStartOffset: Int
    private let indexByLowercasedPath: [String: PKGEntry]

    public init(url: URL) throws {
        let raw = try Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: raw)
    }

    public init(data: Data) throws {
        var cursor = 0

        func readUInt32() throws -> UInt32 {
            guard cursor + 4 <= data.count else {
                throw PKGArchiveError.truncatedHeader
            }
            var value: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &value) { dest in
                data.copyBytes(to: dest, from: cursor..<(cursor + 4))
            }
            cursor += 4
            return UInt32(littleEndian: value)
        }

        func readString(length: Int) throws -> String {
            guard length >= 0, cursor + length <= data.count else {
                throw PKGArchiveError.truncatedEntryTable
            }
            let slice = data[cursor..<(cursor + length)]
            cursor += length
            return String(decoding: slice, as: UTF8.self)
        }

        let magicLen = Int(try readUInt32())
        guard magicLen > 0, magicLen <= 64 else {
            throw PKGArchiveError.truncatedHeader
        }
        let magic = try readString(length: magicLen)
        guard magic.hasPrefix("PKGV") else {
            throw PKGArchiveError.invalidMagic(magic)
        }

        let entryCount = Int(try readUInt32())
        guard entryCount >= 0, entryCount <= 100_000 else {
            throw PKGArchiveError.truncatedEntryTable
        }

        var parsedEntries: [PKGEntry] = []
        parsedEntries.reserveCapacity(entryCount)

        for _ in 0..<entryCount {
            let pathLen = Int(try readUInt32())
            guard pathLen > 0, pathLen <= 4096 else {
                throw PKGArchiveError.truncatedEntryTable
            }
            let path = try readString(length: pathLen)
            let offset = Int(try readUInt32())
            let size = Int(try readUInt32())
            parsedEntries.append(PKGEntry(path: path, offset: offset, size: size))
        }

        let payloadStart = cursor
        var lookup: [String: PKGEntry] = [:]
        lookup.reserveCapacity(parsedEntries.count)

        for entry in parsedEntries {
            let absoluteStart = payloadStart + entry.offset
            let absoluteEnd = absoluteStart + entry.size
            guard entry.offset >= 0, entry.size >= 0, absoluteEnd <= data.count else {
                throw PKGArchiveError.outOfBoundsEntry(entry.path)
            }
            lookup[Self.normalizePath(entry.path)] = entry
        }

        self.version = magic
        self.entries = parsedEntries
        self.data = data
        self.dataStartOffset = payloadStart
        self.indexByLowercasedPath = lookup
    }

    /// Returns the raw bytes for `path` (case-insensitive, slash-normalized).
    public func data(forPath path: String) -> Data? {
        let key = Self.normalizePath(path)
        guard let entry = indexByLowercasedPath[key] else { return nil }
        let start = dataStartOffset + entry.offset
        let end = start + entry.size
        guard start >= 0, end <= data.count else { return nil }
        return data.subdata(in: start..<end)
    }

    public func contains(path: String) -> Bool {
        indexByLowercasedPath[Self.normalizePath(path)] != nil
    }

    private static func normalizePath(_ path: String) -> String {
        path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }
}
