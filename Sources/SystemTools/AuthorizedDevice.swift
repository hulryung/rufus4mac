import Foundation
import DescriptorPassing

public struct AuthorizedDeviceError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String
    public init(message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Opens a device through Apple's `authopen` and receives the open file descriptor.
///
/// The app writes to the descriptor itself. It does not send the image through a pipe to
/// `authopen`. This has two effects:
/// - The caller can check the disk after the password prompt and before the first byte.
/// - A declined prompt is a normal error. It cannot stop the app with SIGPIPE.
public enum AuthorizedDevice {
    public static func open(path: String, helper: String = "/usr/libexec/authopen",
                            isCancelled: () -> Bool = { false }) throws -> Int32 {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw AuthorizedDeviceError(message: "Could not create a socket pair (errno \(errno)).")
        }
        let parent = sockets[0]
        defer { close(parent) }
        // Other child processes must not hold this end open.
        _ = fcntl(parent, F_SETFD, FD_CLOEXEC)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["-stdoutpipe", "-o", String(O_RDWR), path]
        let child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: false)
        process.standardOutput = child
        process.standardInput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do { try process.run() } catch {
            close(sockets[1])
            throw AuthorizedDeviceError(message: "Could not start authopen: \(error.localizedDescription)")
        }
        close(sockets[1])

        while true {
            if isCancelled() {
                process.terminate()
                throw CancellationError()
            }
            var item = pollfd(fd: parent, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 200)
            if ready < 0 && errno != EINTR {
                process.terminate()
                throw AuthorizedDeviceError(message: "Could not wait for authopen (errno \(errno)).")
            }
            if ready > 0 { break }
        }
        let descriptor = RufusReceiveDescriptor(parent)
        guard descriptor >= 0 else {
            process.waitUntilExit()
            let detail = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw AuthorizedDeviceError(message: "macOS did not give access to \(path). "
                + (detail.isEmpty ? "The authorization request was declined or failed." : detail))
        }
        return descriptor
    }

    /// True if `descriptor` is the device that `path` names now.
    public static func descriptor(_ descriptor: Int32, matches path: String) -> Bool {
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, stat(path, &named) == 0 else { return false }
        return opened.st_rdev == named.st_rdev && opened.st_mode & S_IFMT == named.st_mode & S_IFMT
    }
}
