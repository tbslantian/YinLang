import Foundation

enum DSDAudioFormat {
    static func matches(_ item: MediaItem) -> Bool {
        let raw = item.raw
        for key in ["suffix", "format", "codec", "contentType", "mimeType"] {
            let value = raw.string(key).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if ["dsf", "dff", "dsdiff", "dst"].contains(value) || value.contains("audio/dsf") || value.contains("audio/x-dsf") || value.contains("audio/dff") || value.contains("audio/x-dff") || value.contains("audio/dsd") || value.contains("audio/x-dsd") || value.hasPrefix("dsd") { return true }
        }
        return [raw.string("path"), raw.string("filename"), raw.string("url"), item.key].contains {
            let suffix = URL(string: $0)?.pathExtension ?? URL(fileURLWithPath: $0).pathExtension
            return ["dsf", "dff"].contains(suffix.lowercased())
        }
    }
    static func container(_ file: URL) -> String? {
        guard file.isFileURL, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16) else { return nil }
        if data.starts(with: Data("DSD ".utf8)) { return "dsf" }
        if data.count >= 16, data.starts(with: Data("FRM8".utf8)), String(decoding: data[12..<16], as: UTF8.self) == "DSD " { return "dff" }
        return nil
    }
    static func validOriginal(_ file: URL) -> Bool {
        guard let type = container(file), let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size >= 32, let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 80) else { return false }
        if type == "dsf" {
            guard size > 92, data.count == 80, readUInt64(data, offset: 4, littleEndian: true) == 28, readUInt64(data, offset: 12, littleEndian: true) == UInt64(size),
                  String(decoding: data[28..<32], as: UTF8.self) == "fmt " else { return false }
            let length = readUInt64(data, offset: 32, littleEndian: true)
            guard length >= 52, length <= UInt64(size - 40) else { return false }
            try? handle.seek(toOffset: 28 + length)
            guard let chunk = try? handle.read(upToCount: 12), chunk.count == 12, chunk.starts(with: Data("data".utf8)) else { return false }
            let payload = readUInt64(chunk, offset: 4, littleEndian: true)
            return payload > 12 && payload <= UInt64(size) - 28 - length
        }
        let declared = readUInt64(data, offset: 4, littleEndian: false)
        guard declared >= 20, declared <= UInt64(size - 12) else { return false }
        var offset: UInt64 = 16
        for _ in 0..<256 {
            guard offset <= declared, declared + 12 - offset >= 12 else { return false }
            try? handle.seek(toOffset: offset)
            guard let chunk = try? handle.read(upToCount: 12), chunk.count == 12 else { return false }
            let length = readUInt64(chunk, offset: 4, littleEndian: false)
            guard length <= declared - offset else { return false }
            let id = String(decoding: chunk.prefix(4), as: UTF8.self)
            if id == "DSD " || id == "DST " { return length > 0 }
            offset += 12 + length + (length & 1)
        }
        return false
    }
    private static func readUInt64(_ data: Data, offset: Int, littleEndian: Bool) -> UInt64 {
        guard offset >= 0, offset <= data.count, data.count - offset >= 8 else { return 0 }
        var value: UInt64 = 0
        for index in 0..<8 {
            let byteIndex: Int = littleEndian ? offset + 7 - index : offset + index
            let byte: UInt64 = UInt64(data[byteIndex])
            value = (value << 8) | byte
        }
        return value
    }
}
