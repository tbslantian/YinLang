import Foundation

/// Reads the original stereo DSF payload without decoding it to PCM.
final class DSFDoPReader {
    enum ReadError: LocalizedError {
        case unsupported, truncated
        var errorDescription: String? {
            switch self {
            case .unsupported: return "DoP 当前支持立体声 DSD64／DSD128 的 DSF 文件"
            case .truncated: return "DSF 音频数据不完整"
            }
        }
    }

    struct Format: Sendable, Equatable {
        let dsdRate: Int
        let byteCount: UInt64
        let blockSize: Int
        let reverseBits: Bool
        var rate: Double { Double(dsdRate / 16) }
        var frames: UInt64 { byteCount / 2 + byteCount % 2 }
        var duration: Double { Double(byteCount) * 8 / Double(dsdRate) }
    }

    private static let reverse: [UInt8] = (0...255).map { value in
        var result: UInt8 = 0
        for index in 0..<8 { result = (result << 1) | UInt8((value >> index) & 1) }
        return result
    }

    private let handle: FileHandle
    let format: Format
    private var data = Data()
    private var group: UInt64?
    private(set) var frame: UInt64 = 0

    init(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: 92), header.count == 92 else { throw ReadError.truncated }
        self.format = try Self.readFormat(header, fileLength: length)
        self.handle = handle
    }

    static func readFormat(_ data: Data, fileLength: UInt64) throws -> Format {
        let header = Array(data.prefix(92))
        guard header.count == 92, fileLength >= 92 else { throw ReadError.truncated }
        func number(_ offset: Int, _ width: Int) -> UInt64 {
            (0..<width).reduce(0) { $0 | (UInt64(header[offset + $1]) << ($1 * 8)) }
        }
        func tag(_ offset: Int, _ name: String) -> Bool {
            header[offset..<(offset + 4)].elementsEqual(name.utf8)
        }
        let length = number(12, 8), dataLength = number(84, 8)
        let rate = number(56, 4), bitOrder = number(60, 4), samples = number(64, 8), block = number(72, 4)
        guard tag(0, "DSD "), number(4, 8) == 28, length >= 92, length <= fileLength,
              tag(28, "fmt "), number(32, 8) == 52, number(40, 4) == 1, number(44, 4) == 0,
              number(48, 4) == 2, number(52, 4) == 2, rate == 2_822_400 || rate == 5_644_800,
              [1, 8].contains(bitOrder), samples >= 16, samples % 8 == 0,
              (4...65_536).contains(block), block % 2 == 0,
              tag(80, "data"), dataLength >= 12, dataLength <= length - 80 else { throw ReadError.unsupported }
        let bytes = samples / 8
        guard (bytes - 1) / block + 1 <= (dataLength - 12) / (2 * block) else { throw ReadError.truncated }
        return Format(dsdRate: Int(rate), byteCount: bytes, blockSize: Int(block), reverseBits: bitOrder == 1)
    }

    func seek(_ seconds: Double) {
        let seconds = seconds.isFinite ? min(format.duration, max(0, seconds)) : 0
        frame = min(format.frames - 1, UInt64((seconds * format.rate).rounded()))
    }

    func fill(_ destination: UnsafeMutableBufferPointer<UInt8>, carrierFrame: UInt64? = nil) throws -> Int {
        let block = UInt64(format.blockSize)
        let count = Int(min(UInt64(destination.count / 6), format.frames - frame))
        let firstCarrierFrame = carrierFrame ?? frame
        for index in 0..<count {
            let sample = frame * 2, currentGroup = sample / block
            if group != currentGroup {
                try handle.seek(toOffset: 92 + currentGroup * block * 2)
                guard let next = try handle.read(upToCount: format.blockSize * 2),
                      next.count == format.blockSize * 2 else { throw ReadError.truncated }
                data = next
                group = currentGroup
            }
            let offset = Int(sample % block), marker = Self.marker(firstCarrierFrame + UInt64(index))
            for channel in 0..<2 {
                let input = offset + channel * format.blockSize, output = index * 6 + channel * 3
                let first = data[input]
                destination[output + 1] = format.reverseBits ? Self.reverse[Int(first)] : first
                if sample + 1 < format.byteCount {
                    let second = data[input + 1]
                    destination[output] = format.reverseBits ? Self.reverse[Int(second)] : second
                } else { destination[output] = 0x69 }
                destination[output + 2] = marker
            }
            frame += 1
        }
        return count * 6
    }

    static func fillIdle(_ destination: UnsafeMutableBufferPointer<UInt8>, carrierFrame: UInt64) -> Int {
        let count = destination.count / 6
        for frame in 0..<count {
            let offset = frame * 6, marker = Self.marker(carrierFrame + UInt64(frame))
            destination[offset] = 0x69
            destination[offset + 1] = 0x69
            destination[offset + 2] = marker
            destination[offset + 3] = 0x69
            destination[offset + 4] = 0x69
            destination[offset + 5] = marker
        }
        return count * 6
    }

    private static func marker(_ frame: UInt64) -> UInt8 { frame.isMultiple(of: 2) ? 0x05 : 0xfa }
}
