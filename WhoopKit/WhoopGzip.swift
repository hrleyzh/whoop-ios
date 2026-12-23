import Compression
import Foundation
import zlib

/// Standard gzip files, readable by any tool. The trailer's CRC-32 and length
/// let every later reader detect damage.
enum WhoopGzip {
    enum Failure: Error { case compress, verify, sync }

    private static let header = Data([0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF])

    /// Writes `source` compressed to `destination`, then reads the file back and
    /// compares every byte. `source` is never touched. Returns the new size.
    static func compressFile(at source: URL, to destination: URL) throws -> Int64 {
        try autoreleasepool {
            let plain = try Data(contentsOf: source)
            let temporary = destination.appendingPathExtension("partial")
            try? FileManager.default.removeItem(at: temporary)
            do {
                try encode(plain).write(
                    to: temporary, options: .completeFileProtectionUntilFirstUserAuthentication)
                // Callers delete the original next, so this must survive a power loss.
                let handle = try FileHandle(forWritingTo: temporary)
                defer { try? handle.close() }
                guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 else { throw Failure.sync }
                guard try decode(Data(contentsOf: temporary)) == plain else { throw Failure.verify }
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
    }

    static func encode(_ plain: Data) throws -> Data {
        guard let length = UInt32(exactly: plain.count),
            let body = transform(plain, capacity: plain.count + plain.count / 100 + 1_024, compression_encode_buffer)
        else { throw Failure.compress }
        return header + body + littleEndian(checksum(plain)) + littleEndian(length)
    }

    static func decode(_ file: Data) throws -> Data {
        let file = Data(file)
        guard file.count >= header.count + 8, file.prefix(header.count) == header else { throw Failure.verify }
        let trailer = file.suffix(8)
        let length = trailer.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        // One spare byte exposes a stream longer than its trailer claims.
        guard
            let plain = transform(
                Data(file.dropFirst(header.count).dropLast(8)), capacity: length + 1, compression_decode_buffer),
            plain.count == length, trailer.prefix(4) == littleEndian(checksum(plain))
        else { throw Failure.verify }
        return plain
    }

    private typealias Coder = (
        UnsafeMutablePointer<UInt8>, Int, UnsafePointer<UInt8>, Int, UnsafeMutableRawPointer?, compression_algorithm
    ) -> Int

    private static func transform(_ source: Data, capacity: Int, _ coder: Coder) -> Data? {
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { destination in
            source.withUnsafeBytes { bytes in
                guard let to = destination.bindMemory(to: UInt8.self).baseAddress,
                    let from = bytes.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return coder(to, capacity, from, bytes.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return output.prefix(written)
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            UInt32(truncatingIfNeeded: crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
