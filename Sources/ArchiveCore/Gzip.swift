import Compression
import Foundation

/// gzip files (RFC 1952) for backup snapshots, on Apple's Compression framework.
///
/// Why not zlib's `gzopen`, which is three lines: linking `-lz` picks up
/// whatever `libz` comes first on the linker's search path, and a Mac with an
/// old Homebrew-era `/usr/local/lib/libz.dylib` (the machine this was first
/// built on had a 2012 x86_64 one) fails to link. Compression.framework is
/// always the system's. It only does raw DEFLATE, so the ten-byte header and
/// the CRC-32/length trailer are written here.
///
/// The files are ordinary gzip: `gunzip -c SNAPSHOT.db.gz > meetings.db`
/// (SPEC §9) and Python's `gzip` read them, and this reads theirs.
enum Gzip {
    struct Failure: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// CRC-32 as gzip defines it (polynomial 0xEDB88320, reflected).
    struct CRC32 {
        private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
            var c = UInt32(n)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            return c
        }
        private var state: UInt32 = 0xFFFF_FFFF

        mutating func update(_ bytes: UnsafeRawBufferPointer) {
            let table = Self.table
            var s = state
            for byte in bytes { s = table[Int((s ^ UInt32(byte)) & 0xFF)] ^ (s >> 8) }
            state = s
        }

        var value: UInt32 { state ^ 0xFFFF_FFFF }
    }

    private static let chunk = 1 << 16

    /// Run `input` through a DEFLATE encoder or decoder, handing each piece of
    /// output to `emit`. `finish` flushes the stream; returns true at its end.
    private final class Stream {
        let pointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Gzip.chunk)

        init(_ operation: compression_stream_operation) throws {
            guard compression_stream_init(pointer, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                pointer.deallocate()
                buffer.deallocate()
                throw Failure(reason: "the system compressor could not start")
            }
        }

        deinit {
            compression_stream_destroy(pointer)
            pointer.deallocate()
            buffer.deallocate()
        }

        func process(_ input: UnsafeRawBufferPointer, finish: Bool, emit: (Data) throws -> Void) throws -> Bool {
            // The stream needs a non-null source pointer even for zero bytes.
            pointer.pointee.src_ptr = input.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buffer)
            pointer.pointee.src_size = input.count
            while true {
                pointer.pointee.dst_ptr = buffer
                pointer.pointee.dst_size = Gzip.chunk
                let status = compression_stream_process(pointer, finish ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                guard status != COMPRESSION_STATUS_ERROR else { throw Failure(reason: "the data is damaged") }
                let produced = Gzip.chunk - pointer.pointee.dst_size
                if produced > 0 { try emit(Data(bytes: buffer, count: produced)) }
                if status == COMPRESSION_STATUS_END { return true }
                // Done with this input once it is all consumed AND the output
                // buffer wasn't filled to the brim (a full buffer means more is
                // waiting). When finishing, only END ends the loop.
                if !finish, pointer.pointee.src_size == 0, pointer.pointee.dst_size > 0 { return false }
                // Finishing with no input left and nothing produced means the
                // stream will never reach END: the input was cut short.
                if finish, produced == 0, pointer.pointee.src_size == 0 { return false }
            }
        }
    }

    static func compress(_ source: URL, to target: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        // Created owner-only: a snapshot holds every transcript, and a file made
        // 0644 would be readable by other accounts for as long as it takes to
        // write, even if it is narrowed afterwards.
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: Self.ownerOnly),
              let out = FileHandle(forWritingAtPath: target.path)
        else { throw Failure(reason: "couldn't create \(target.lastPathComponent)") }
        defer { try? out.close() }

        // magic, method 8 (deflate), no flags, no mtime, no extra flags, OS 255
        // (unknown). No mtime or file name, so the same archive compresses to
        // the same bytes whenever it is backed up.
        try out.write(contentsOf: Data([0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF]))
        let stream = try Stream(COMPRESSION_STREAM_ENCODE)
        var crc = CRC32()
        var size: UInt32 = 0
        var last = false
        while !last {
            // One pool per megabyte. FileHandle hands back autoreleased
            // buffers, and without a pool to drain they all live until this
            // function returns: a 281 MB archive measured 288 MB of memory to
            // back up, every night. With the pool it is the size of one chunk.
            try autoreleasepool {
                let data = try input.read(upToCount: 1 << 20) ?? Data()
                last = data.isEmpty
                try data.withUnsafeBytes { bytes in
                    crc.update(bytes)
                    _ = try stream.process(bytes, finish: last) { try out.write(contentsOf: $0) }
                }
                // gzip stores the length modulo 2^32, so wrapping is correct, not a bug.
                size &+= UInt32(truncatingIfNeeded: data.count)
            }
        }
        var trailer = Data()
        for value in [crc.value, size] {
            trailer.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) })
        }
        try out.write(contentsOf: trailer)
        // Onto the disk before anything is pruned on the strength of it.
        try out.synchronize()
    }

    static var ownerOnly: [FileAttributeKey: Any] { [.posixPermissions: 0o600] }

    /// Unpack a gzip file. A file that isn't gzip (a plain `.db` snapshot) is
    /// copied as is, so restore takes either kind of snapshot.
    static func decompress(_ source: URL, to target: URL) throws {
        try? FileManager.default.removeItem(at: target)
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: ownerOnly),
              let out = FileHandle(forWritingAtPath: target.path)
        else { throw Failure(reason: "couldn't write next to the archive") }
        defer { try? out.close() }
        if try !decode(source, into: out) {
            // Not gzip: copied through the same owner-only file, in pieces, so
            // a plain snapshot neither loads whole into memory nor lands 0644.
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            var more = true
            while more {
                try autoreleasepool {
                    let data = try input.read(upToCount: 1 << 20) ?? Data()
                    more = !data.isEmpty
                    try out.write(contentsOf: data)
                }
            }
        }
        try out.synchronize()
    }

    /// Read a gzip file through to its end and check its CRC-32 and length,
    /// writing nothing. Run on a finished snapshot before older ones are
    /// pruned: the copy that was checked as a database is the uncompressed
    /// one, and a compressor that went wrong (a full disk mid-write is the
    /// likely way) would otherwise leave a broken file as the newest backup.
    static func verify(_ source: URL) throws {
        guard try decode(source, into: nil) else {
            throw Failure(reason: "\(source.lastPathComponent) is not a gzip file")
        }
    }

    /// Decode `source` into `out` (or nowhere), checking the trailer. Returns
    /// false, having written nothing, when `source` isn't gzip at all.
    private static func decode(_ source: URL, into out: FileHandle?) throws -> Bool {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count >= 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else {
            return false
        }
        let bytes = [UInt8](data.prefix(min(data.count, 1 << 16)))   // the header is tiny; only it is copied
        guard bytes[2] == 8 else { throw Failure(reason: "\(source.lastPathComponent) uses an unknown compression method") }
        let flags = bytes[3]
        var i = 10
        func bad() -> Failure { Failure(reason: "\(source.lastPathComponent) is damaged and can't be unpacked") }
        if flags & 0x04 != 0 {                       // FEXTRA: two-byte length, then that many bytes
            guard i + 2 <= bytes.count else { throw bad() }
            i += 2 + Int(bytes[i]) + Int(bytes[i + 1]) << 8
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {   // FNAME, FCOMMENT: zero-terminated
            while i < bytes.count, bytes[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 0x02 != 0 { i += 2 }              // FHCRC
        guard i <= bytes.count, data.count >= i + 8 else { throw bad() }

        let stream = try Stream(COMPRESSION_STREAM_DECODE)
        var crc = CRC32()
        var size: UInt32 = 0
        do {
            // Read straight from the mapped file. Copying the body out first
            // (as this once did) puts the whole snapshot in memory to restore it.
            let ended = try data.withUnsafeBytes { whole in
                let raw = UnsafeRawBufferPointer(rebasing: whole[i..<(whole.count - 8)])
                return try stream.process(raw, finish: true) { piece in
                    try autoreleasepool {
                        piece.withUnsafeBytes { crc.update($0) }
                        size &+= UInt32(truncatingIfNeeded: piece.count)
                        try out?.write(contentsOf: piece)
                    }
                }
            }
            guard ended else { throw bad() }
        } catch is Failure {
            throw bad()
        }
        // The trailer is how a truncated or bit-rotted snapshot is caught
        // before it replaces a good archive.
        let trailer = [UInt8](data.suffix(8))
        func le(_ at: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(trailer[at + $1]) << (8 * UInt32($1)) } }
        guard le(0) == crc.value, le(4) == size else { throw bad() }
        return true
    }
}
