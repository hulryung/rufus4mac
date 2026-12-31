import XCTest
import DescriptorPassing
import TestSupport
@testable import SystemTools

final class AuthorizedDeviceTests: XCTestCase {
    /// The helper exits early when the user declines the password prompt. This must be an error.
    /// The old pipe design stopped the app with SIGPIPE.
    func testADeclinedPromptIsAnError() {
        XCTAssertThrowsError(try AuthorizedDevice.open(path: "/dev/null", helper: "/usr/bin/false")) {
            XCTAssertTrue("\($0)".contains("did not give access"), "\($0)")
        }
    }

    func testTheHelperErrorTextIsReported() throws {
        let helper = try script("echo 'no permission' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: helper) }
        XCTAssertThrowsError(try AuthorizedDevice.open(path: "/dev/null", helper: helper.path)) {
            XCTAssertTrue("\($0)".contains("no permission"), "\($0)")
        }
    }

    func testCancellationDoesNotWaitForThePrompt() throws {
        let helper = try script("exec sleep 30")
        defer { try? FileManager.default.removeItem(at: helper) }
        let start = Date()
        XCTAssertThrowsError(try AuthorizedDevice.open(
            path: "/dev/null", helper: helper.path, isCancelled: { Date().timeIntervalSince(start) > 0.3 })) {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// The user owns the device of a test image, so the real authopen does not show a prompt.
    func testTheRealAuthopenGivesAWritableDescriptor() throws {
        let device = try HdiutilDevice(sizeMB: 16)
        defer { device.detach() }
        let start = Date()
        let descriptor: Int32
        do {
            descriptor = try AuthorizedDevice.open(path: device.bsdRawPath,
                                                   isCancelled: { Date().timeIntervalSince(start) > 10 })
        } catch is CancellationError { throw XCTSkip("authopen shows a prompt on this Mac") }
        defer { close(descriptor) }
        XCTAssertTrue(AuthorizedDevice.descriptor(descriptor, matches: device.bsdRawPath))
        let block = [UInt8](repeating: 7, count: 512)
        XCTAssertEqual(write(descriptor, block, 512), 512)
    }

    func testADescriptorCrossesTheSocket() throws {
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        defer { sockets.forEach { close($0) } }
        let original = open("/dev/null", O_RDWR)
        defer { close(original) }
        XCTAssertEqual(RufusSendDescriptor(sockets[0], original), 0)
        let received = RufusReceiveDescriptor(sockets[1])
        XCTAssertGreaterThanOrEqual(received, 0)
        defer { close(received) }
        XCTAssertTrue(AuthorizedDevice.descriptor(received, matches: "/dev/null"))
        XCTAssertFalse(AuthorizedDevice.descriptor(received, matches: "/dev/zero"))
    }

    func testAClosedSocketGivesNoDescriptor() {
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        close(sockets[0])
        XCTAssertEqual(RufusReceiveDescriptor(sockets[1]), -1)
        close(sockets[1])
    }

    private func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
