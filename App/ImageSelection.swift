import Foundation
import Combine
import RufusCore
import DiskDiscovery
import SystemTools
import WindowsMedia

@MainActor
final class ImageSelection: ObservableObject {
    @Published var imageURL: URL?
    @Published var imageSize: UInt64 = 0
    @Published var sha256Base64: String?
    @Published var errorText: String?
    @Published var hashing = false
    @Published var isWindows = false

    func fits(disk: DiskInfo) -> Bool { imageSize > 0 && imageSize <= disk.sizeBytes }

    func select(url: URL) {
        errorText = nil
        imageURL = url
        sha256Base64 = nil
        isWindows = false
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        imageSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Compute the source hash off the main actor (used for verification).
    func computeHash() async {
        guard let url = imageURL else { return }
        hashing = true
        defer { hashing = false }

        // Detect Windows first (cheap: mount + check a few paths). The Windows path
        // doesn't need a source hash, so skip the expensive full-image SHA for it.
        enum Detection { case windows, other, failed(String) }
        let detected: Detection = await Task.detached {
            do {
                switch try ImageFormat.problem(at: url) {
                case .compressedDiskImage:
                    return .failed("This is a macOS disk image container. A direct copy will not start a computer. Convert it to a raw image first: hdiutil convert image.dmg -format UDTO -o image")
                case .encryptedDiskImage:
                    return .failed("This disk image is encrypted. Choose an image that is not encrypted.")
                case nil: break
                }
            } catch { return .failed("Could not read this image. Choose an accessible image file and try again.") }
            let inspector = ISOInspector(runner: SystemProcessRunner())
            if let info = try? inspector.mountAndInspect(isoPath: url.path) {
                defer { inspector.detach(mountPoint: info.mountPoint) }
                return info.isWindows ? .windows : .other
            }
            // macOS cannot mount many Linux images, and a direct copy is correct for them.
            // A Windows image uses UDF, and a direct copy of it does not start a computer.
            if (try? ImageFormat.hasUDF(at: url)) == true {
                return .failed("macOS could not open this image. It can be a damaged Windows installer. Eject any open copy of the image, or download it again.")
            }
            return .other
        }.value
        switch detected {
        case .failed(let message): errorText = message; return
        case .windows: isWindows = true; return
        case .other: break
        }

        let base64: String? = await Task.detached {
            guard let src = try? FileImageSource(url: url) else { return nil }
            defer { src.close() }
            return (try? WriteEngine.sha256(of: src))?.base64EncodedString()
        }.value
        sha256Base64 = base64
        if base64 == nil {
            errorText = "Could not read this image. Choose an accessible image file and try again."
        }
    }
}
