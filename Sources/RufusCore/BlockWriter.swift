import Foundation

/// A destination that accepts sequential writes of (caller-aligned) buffers.
public protocol BlockWriter: AnyObject {
    /// Write the entire buffer. Throws `WriteError.shortWrite` on a partial write.
    func write(_ data: Data) throws
    /// Flush and release the underlying resource.
    func finish() throws
}

/// A `BlockWriter` backed by a regular file (used in unit tests and for
/// developing the streaming logic without a device).
/// Single-task ownership; not safe for concurrent use.
public final class FileBlockWriter: BlockWriter, @unchecked Sendable {
    private let handle: FileHandle
    private var closed = false

    public init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: url)
    }

    public func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
    }

    public func finish() throws {
        guard !closed else { return }
        closed = true
        try handle.synchronize()
        try handle.close()
    }
}

/// A `BlockWriter` backed by a POSIX file descriptor opened on a device
/// (`/dev/rdiskN`). Writes must be sector-aligned by the caller (WriteEngine).
/// Single-task ownership; not safe for concurrent use.
public final class DeviceBlockWriter: BlockWriter, @unchecked Sendable {
    private let fd: Int32
    private var closed = false

    /// Open the device for writing. `O_SYNC` ensures data hits the medium.
    public init(devicePath: String) throws {
        let fd = open(devicePath, O_WRONLY | O_SYNC)
        guard fd >= 0 else { throw WriteError.deviceOpenFailed(errno: errno) }
        self.fd = fd
    }

    /// Take ownership of an open descriptor. `finish()` closes it.
    public init(fileDescriptor: Int32) { self.fd = fileDescriptor }

    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            var written = 0
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            while written < data.count {
                let n = Foundation.write(fd, base + written, data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WriteError.writeFailed(errno: errno)
                }
                if n == 0 { throw WriteError.shortWrite(expected: data.count, actual: written) }
                written += n
            }
        }
    }

    public func finish() throws {
        guard !closed else { return }
        closed = true
        // Some raw devices do not support fsync. Their writes do not use the buffer cache.
        if fsync(fd) != 0, ![ENOTTY, EINVAL, ENOTSUP].contains(errno) {
            let e = errno
            close(fd)
            throw WriteError.writeFailed(errno: e)
        }
        close(fd)
    }

    deinit { if !closed { close(fd) } }
}
